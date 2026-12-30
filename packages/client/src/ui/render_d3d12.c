#define COBJMACROS
#define INITGUID
#include <d3d12.h>
#include <d3dcompiler.h>
#include "render_backend.h"
#include <dxgi1_5.h>

typedef ID3D12Resource *Buffer;
#include "upload.h"

enum { CAPACITY = 16384 };
struct Image {
    Buffer resource;
    D3D12_RESOURCE_STATES state;
    UINT index;
};
typedef struct {
    ID3D12CommandAllocator *allocator;
    UINT64 fence;
    Page *pages;
} Frame;
static Frame frames[RB_FRAMES], *frame;
static ID3D12Device *rb_dev;
static IDXGISwapChain3 *rb_chain;
static ID3D12CommandQueue *queue;
static ID3D12GraphicsCommandList *list;
static ID3D12RootSignature *root;
static ID3D12PipelineState *pipes[RB_MERGE + 1];
static ID3D12DescriptorHeap *srv, *rtv, *samplers;
static ID3D12Fence *fence;
static HANDLE event;
static UINT64 serial;
static UINT available[CAPACITY], remaining;
static Image backs[RB_FRAMES], *screen;
static Buffer readback;
static UINT pitch;

#define RELEASE(obj)                                                                                                                  \
    do {                                                                                                                              \
        if (obj) {                                                                                                                    \
            IUnknown_Release((IUnknown *)(obj));                                                                                      \
            (obj) = NULL;                                                                                                             \
        }                                                                                                                             \
    } while (0)

static int rb_w, rb_h;
static UINT rb_interval = 1, rb_flags;
static bool rb_tearing;

SDL_WindowFlags rb_window_flags(void) { return 0; }

// Reflex through nvapi64.dll, which only NVIDIA's driver ships; ids and layouts from nvapi.h and nvapi_interface.h.
typedef struct {
    UINT32 version;
    UINT8 low_latency, boost;
    UINT32 min_interval_us;
    UINT8 use_markers, min_queue, reserved[30];
} rb_nv_sleep_mode;
typedef struct {
    UINT32 version;
    UINT64 frame;
    int marker;
    UINT64 reserved0;
    UINT8 reserved[56];
} rb_nv_marker;
enum { RB_SIM_START, RB_SIM_END, RB_SUBMIT_START, RB_SUBMIT_END, RB_PRESENT_START, RB_PRESENT_END };
static int (*rb_nv_set_sleep_mode)(IUnknown *, rb_nv_sleep_mode *);
static int (*rb_nv_sleep)(IUnknown *);
static int (*rb_nv_set_marker)(IUnknown *, rb_nv_marker *);
static int rb_reflex_mode;
static UINT64 rb_frame_id = 1;

static void rb_nv_load(void) {
    HMODULE dll = LoadLibraryA("nvapi64.dll");
    if (!dll) return;
    void *(*query)(UINT32) = (void *(*)(UINT32))(void *)GetProcAddress(dll, "nvapi_QueryInterface");
    if (!query) return;
    int (*init)(void) = (int (*)(void))query(0x0150e828);
    if (!init || init() != 0) return;
    rb_nv_set_sleep_mode = (int (*)(IUnknown *, rb_nv_sleep_mode *))query(0xac1ca9e0);
    rb_nv_sleep = (int (*)(IUnknown *))query(0x852cd1d2);
    rb_nv_set_marker = (int (*)(IUnknown *, rb_nv_marker *))query(0xd9984c05);
    if (!rb_nv_sleep || !rb_nv_set_marker) rb_nv_set_sleep_mode = NULL;
}

static void rb_nv_mark(int marker) {
    if (!rb_nv_set_sleep_mode || !rb_reflex_mode) return;
    rb_nv_marker m = { .version = sizeof m | 1u << 16, .frame = rb_frame_id, .marker = marker };
    rb_nv_set_marker((IUnknown *)rb_dev, &m);
}

static bool rb_can_tear(void) {
    IDXGIFactory5 *f = NULL;
    BOOL ok = FALSE;
    if (SUCCEEDED(CreateDXGIFactory1(&IID_IDXGIFactory5, (void **)&f))) {
        if (FAILED(IDXGIFactory5_CheckFeatureSupport(f, DXGI_FEATURE_PRESENT_ALLOW_TEARING, &ok, sizeof ok))) ok = FALSE;
        IDXGIFactory5_Release(f);
    }
    return ok;
}

void rb_set_vsync(int mode) {
    rb_interval = mode == 1 ? 1 : 0;
    // Adaptive replaces a waiting frame without tearing; off shows a frame at once.
    rb_flags = mode == 0 && rb_tearing ? DXGI_PRESENT_ALLOW_TEARING : 0;
}

void rb_set_reflex(int mode) {
    rb_reflex_mode = mode;
    if (!rb_nv_set_sleep_mode) return;
    rb_nv_sleep_mode m = { .version = sizeof m | 1u << 16, .low_latency = mode != 0, .boost = mode != 0 && mode != 1 };
    rb_nv_set_sleep_mode((IUnknown *)rb_dev, &m);
}

void rb_wait_frame(void) {
    if (!rb_nv_set_sleep_mode || !rb_reflex_mode) return;
    rb_nv_sleep((IUnknown *)rb_dev);
    rb_nv_mark(RB_SIM_START);
}

void rb_present(void) {
    rb_nv_mark(RB_SUBMIT_END);
    rb_nv_mark(RB_PRESENT_START);
    if (FAILED(IDXGISwapChain3_Present(rb_chain, rb_interval, rb_flags))) SDL_Log("D3D12 present failed");
    rb_nv_mark(RB_PRESENT_END);
    rb_frame_id++;
}

static D3D12_CPU_DESCRIPTOR_HANDLE cpu(ID3D12DescriptorHeap *heap, UINT i) {
    D3D12_CPU_DESCRIPTOR_HANDLE h;
    heap->lpVtbl->GetCPUDescriptorHandleForHeapStart(heap, &h);
    D3D12_DESCRIPTOR_HEAP_TYPE kind = heap == srv   ? D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV
                                      : heap == rtv ? D3D12_DESCRIPTOR_HEAP_TYPE_RTV
                                                    : D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER;
    h.ptr += i * ID3D12Device_GetDescriptorHandleIncrementSize(rb_dev, kind);
    return h;
}

static D3D12_GPU_DESCRIPTOR_HANDLE gpu(ID3D12DescriptorHeap *heap, UINT i) {
    D3D12_GPU_DESCRIPTOR_HANDLE h;
    heap->lpVtbl->GetGPUDescriptorHandleForHeapStart(heap, &h);
    h.ptr += i * ID3D12Device_GetDescriptorHandleIncrementSize(rb_dev, heap == srv ? D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV
                                                                                   : D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER);
    return h;
}

static bool heap(ID3D12DescriptorHeap **out, D3D12_DESCRIPTOR_HEAP_TYPE type, UINT n) {
    D3D12_DESCRIPTOR_HEAP_DESC d = { .Type = type,
                                     .NumDescriptors = n,
                                     .Flags = type == D3D12_DESCRIPTOR_HEAP_TYPE_RTV ? 0 : D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE };
    return SUCCEEDED(ID3D12Device_CreateDescriptorHeap(rb_dev, &d, &IID_ID3D12DescriptorHeap, (void **)out));
}

static bool bindings(void) {
    D3D12_DESCRIPTOR_RANGE ranges[4];
    D3D12_ROOT_PARAMETER params[5] = { 0 };
    for (UINT i = 0; i < 4; i++) {
        ranges[i] =
            (D3D12_DESCRIPTOR_RANGE){ .RangeType = i == 3 ? D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER : D3D12_DESCRIPTOR_RANGE_TYPE_SRV,
                                      .NumDescriptors = 1,
                                      .BaseShaderRegister = i == 3 ? 1 : i };
        params[i].ParameterType = D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE;
        params[i].DescriptorTable = (D3D12_ROOT_DESCRIPTOR_TABLE){ 1, &ranges[i] };
        params[i].ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL;
    }
    params[4].ParameterType = D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS;
    params[4].Constants.Num32BitValues = 4;
    params[4].ShaderVisibility = D3D12_SHADER_VISIBILITY_VERTEX;
    D3D12_STATIC_SAMPLER_DESC linear = { .Filter = D3D12_FILTER_MIN_MAG_MIP_LINEAR,
                                         .AddressU = D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
                                         .AddressV = D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
                                         .AddressW = D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
                                         .ComparisonFunc = D3D12_COMPARISON_FUNC_ALWAYS,
                                         .MaxAnisotropy = 1,
                                         .ShaderRegister = 2,
                                         .ShaderVisibility = D3D12_SHADER_VISIBILITY_PIXEL };
    D3D12_ROOT_SIGNATURE_DESC desc = { 5, params, 1, &linear, D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT };
    ID3DBlob *blob = NULL;
    if (FAILED(D3D12SerializeRootSignature(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &blob, NULL))) return false;
    HRESULT hr = ID3D12Device_CreateRootSignature(rb_dev, 0, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob),
                                                  &IID_ID3D12RootSignature, (void **)&root);
    RELEASE(blob);
    if (FAILED(hr) || !heap(&srv, D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, CAPACITY) ||
        !heap(&rtv, D3D12_DESCRIPTOR_HEAP_TYPE_RTV, CAPACITY + RB_FRAMES) || !heap(&samplers, D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER, 2))
        return false;
    for (int i = 0; i < 2; i++) {
        D3D12_SAMPLER_DESC d = { .Filter = i ? D3D12_FILTER_MIN_MAG_MIP_POINT : linear.Filter,
                                 .AddressU = linear.AddressU,
                                 .AddressV = linear.AddressV,
                                 .AddressW = linear.AddressW,
                                 .ComparisonFunc = linear.ComparisonFunc,
                                 .MaxAnisotropy = 1 };
        ID3D12Device_CreateSampler(rb_dev, &d, cpu(samplers, i));
    }
    for (UINT i = 0; i < CAPACITY; i++)
        available[i] = i;
    remaining = CAPACITY;
    return true;
}

bool rb_setup(SDL_Window *win) {
    HWND hwnd = (HWND)SDL_GetPointerProperty(SDL_GetWindowProperties(win), SDL_PROP_WINDOW_WIN32_HWND_POINTER, NULL);
    if (!hwnd || FAILED(D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&rb_dev))) return false;
    D3D12_COMMAND_QUEUE_DESC q = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
    if (FAILED(ID3D12Device_CreateCommandQueue(rb_dev, &q, &IID_ID3D12CommandQueue, (void **)&queue))) goto fail;
    rb_tearing = rb_can_tear();
    SDL_GetWindowSizeInPixels(win, &rb_w, &rb_h);
    DXGI_SWAP_CHAIN_DESC1 sd = { .Width = rb_w,
                                 .Height = rb_h,
                                 .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
                                 .SampleDesc.Count = 1,
                                 .BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT,
                                 .BufferCount = RB_FRAMES,
                                 .SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD,
                                 .Flags = rb_tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0 };
    IDXGIFactory2 *factory = NULL;
    IDXGISwapChain1 *swap = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory2, (void **)&factory))) goto fail;
    HRESULT hr = IDXGIFactory2_CreateSwapChainForHwnd(factory, (IUnknown *)queue, hwnd, &sd, NULL, NULL, &swap);
    RELEASE(factory);
    if (FAILED(hr)) goto fail;
    hr = IDXGISwapChain1_QueryInterface(swap, &IID_IDXGISwapChain3, (void **)&rb_chain);
    RELEASE(swap);
    if (FAILED(hr) || !bindings()) goto fail;
    for (int i = 0; i < RB_FRAMES; i++)
        if (FAILED(ID3D12Device_CreateCommandAllocator(rb_dev, q.Type, &IID_ID3D12CommandAllocator, (void **)&frames[i].allocator)))
            goto fail;
    if (FAILED(ID3D12Device_CreateCommandList(rb_dev, 0, q.Type, frames[0].allocator, NULL, &IID_ID3D12GraphicsCommandList,
                                              (void **)&list)) ||
        FAILED(ID3D12GraphicsCommandList_Close(list)) ||
        FAILED(ID3D12Device_CreateFence(rb_dev, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence)))
        goto fail;
    event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!event) goto fail;
    rb_nv_load();
    return true;
fail:
    rb_shutdown();
    return false;
}

static bool wait_for(UINT64 value) {
    if (ID3D12Fence_GetCompletedValue(fence) >= value) return true;
    return SUCCEEDED(ID3D12Fence_SetEventOnCompletion(fence, value, event)) && WaitForSingleObject(event, INFINITE) == WAIT_OBJECT_0;
}

void rb_idle(void) {
    if (FAILED(ID3D12CommandQueue_Signal(queue, fence, ++serial)) || !wait_for(serial)) SDL_Log("D3D12 fence failed");
}

void rb_shutdown(void) {
    RELEASE(list);
    RELEASE(readback);
    for (int i = 0; i < RB_FRAMES; i++) {
        RELEASE(backs[i].resource);
        RELEASE(frames[i].allocator);
        frames[i].fence = 0;
        reset_pages(&frames[i].pages, true);
    }
    for (int i = 0; i <= RB_MERGE; i++)
        RELEASE(pipes[i]);
    if (event) CloseHandle(event);
    event = NULL;
    RELEASE(fence);
    RELEASE(root);
    RELEASE(srv);
    RELEASE(rtv);
    RELEASE(samplers);
    RELEASE(rb_chain);
    RELEASE(queue);
    RELEASE(rb_dev);
}

static ID3DBlob *compile(Shader s, const char *profile) {
    ID3DBlob *code = NULL, *errors = NULL;
    HRESULT hr = D3DCompile(s.data, s.size - 1, NULL, NULL, NULL, "main", profile, D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &code, &errors);
    if (errors) SDL_Log("D3DCompile: %s", (char *)ID3D10Blob_GetBufferPointer(errors));
    RELEASE(errors);
    return SUCCEEDED(hr) ? code : NULL;
}

bool rb_pipeline(int i, Shader vs, Shader fs) {
    ID3DBlob *v = compile(vs, "vs_5_0"), *f = compile(fs, "ps_5_0");
    bool ok = false;
    if (v && f) {
        bool sprite = i < RB_FIRST_PASS, add = i == RB_ADD;
        D3D12_INPUT_ELEMENT_DESC attrs[] = { { "TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0, 0, 0 },
                                             { "TEXCOORD", 1, DXGI_FORMAT_R32G32_FLOAT, 0, 8, 0, 0 },
                                             { "TEXCOORD", 2, DXGI_FORMAT_R8G8B8A8_UNORM, 0, 16, 0, 0 } };
        D3D12_GRAPHICS_PIPELINE_STATE_DESC d = {
            .pRootSignature = root,
            .VS = { ID3D10Blob_GetBufferPointer(v), ID3D10Blob_GetBufferSize(v) },
            .PS = { ID3D10Blob_GetBufferPointer(f), ID3D10Blob_GetBufferSize(f) },
            .SampleMask = UINT_MAX,
            .SampleDesc.Count = 1,
            .NumRenderTargets = 1,
            .RTVFormats[0] = sprite || i == RB_MERGE ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_R16G16B16A16_FLOAT,
            .RasterizerState = { .FillMode = D3D12_FILL_MODE_SOLID, .CullMode = D3D12_CULL_MODE_NONE, .DepthClipEnable = TRUE },
            .InputLayout = { attrs, sprite ? 3 : 0 },
            .PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
            .BlendState.RenderTarget[0] = { .BlendEnable = sprite,
                                            .SrcBlend = D3D12_BLEND_SRC_ALPHA,
                                            .DestBlend = add ? D3D12_BLEND_ONE : D3D12_BLEND_INV_SRC_ALPHA,
                                            .BlendOp = D3D12_BLEND_OP_ADD,
                                            .SrcBlendAlpha = add ? D3D12_BLEND_ZERO : D3D12_BLEND_ONE,
                                            .DestBlendAlpha = add ? D3D12_BLEND_ONE : D3D12_BLEND_INV_SRC_ALPHA,
                                            .BlendOpAlpha = D3D12_BLEND_OP_ADD,
                                            .RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL }
        };
        ok = SUCCEEDED(ID3D12Device_CreateGraphicsPipelineState(rb_dev, &d, &IID_ID3D12PipelineState, (void **)&pipes[i]));
    }
    RELEASE(v);
    RELEASE(f);
    return ok;
}

int rb_limit(void) { return D3D12_REQ_TEXTURE2D_U_OR_V_DIMENSION; }

static Buffer resource(D3D12_RESOURCE_DESC d, D3D12_HEAP_TYPE type, D3D12_RESOURCE_STATES state) {
    D3D12_HEAP_PROPERTIES props = { .Type = type, .CreationNodeMask = 1, .VisibleNodeMask = 1 };
    Buffer b = NULL;
    if (FAILED(ID3D12Device_CreateCommittedResource(rb_dev, &props, D3D12_HEAP_FLAG_NONE, &d, state, NULL, &IID_ID3D12Resource,
                                                    (void **)&b)))
        return NULL;
    return b;
}

static Buffer buffer(size_t bytes, bool upload) {
    D3D12_RESOURCE_DESC d = { .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER,
                              .Width = bytes,
                              .Height = 1,
                              .DepthOrArraySize = 1,
                              .MipLevels = 1,
                              .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
                              .SampleDesc.Count = 1 };
    return resource(d, upload ? D3D12_HEAP_TYPE_UPLOAD : D3D12_HEAP_TYPE_READBACK,
                    upload ? D3D12_RESOURCE_STATE_GENERIC_READ : D3D12_RESOURCE_STATE_COPY_DEST);
}

static bool map_page(Page *p) {
    p->buffer = buffer(p->size, true);
    return p->buffer && SUCCEEDED(ID3D12Resource_Map(p->buffer, 0, &(D3D12_RANGE){ 0 }, (void **)&p->data));
}

static void free_buffer(Buffer b) { RELEASE(b); }

Image *rb_new_image(int w, int h, bool target, bool half) {
    if (!remaining) return NULL;
    Image *img = SDL_calloc(1, sizeof *img);
    if (!img) return NULL;
    D3D12_RESOURCE_DESC d = { .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
                              .Width = w,
                              .Height = h,
                              .DepthOrArraySize = 1,
                              .MipLevels = 1,
                              .SampleDesc.Count = 1,
                              .Format = half ? DXGI_FORMAT_R16G16B16A16_FLOAT : DXGI_FORMAT_R8G8B8A8_UNORM,
                              .Flags = target ? D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET : 0 };
    img->state = target ? D3D12_RESOURCE_STATE_RENDER_TARGET : D3D12_RESOURCE_STATE_COPY_DEST;
    img->resource = resource(d, D3D12_HEAP_TYPE_DEFAULT, img->state);
    if (!img->resource) {
        SDL_free(img);
        return NULL;
    }
    img->index = available[--remaining];
    ID3D12Device_CreateShaderResourceView(rb_dev, img->resource, NULL, cpu(srv, img->index));
    if (target) ID3D12Device_CreateRenderTargetView(rb_dev, img->resource, NULL, cpu(rtv, img->index));
    return img;
}

void rb_destroy(Image *img) {
    available[remaining++] = img->index;
    RELEASE(img->resource);
    SDL_free(img);
}

static void transition(Image *img, D3D12_RESOURCE_STATES to) {
    if (img->state == to) return;
    D3D12_RESOURCE_BARRIER b = { .Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION, .Transition = { img->resource, 0, img->state, to } };
    ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &b);
    img->state = to;
}

bool rb_start(int slot) {
    frame = &frames[slot];
    if (!wait_for(frame->fence) || FAILED(ID3D12CommandAllocator_Reset(frame->allocator)) ||
        FAILED(ID3D12GraphicsCommandList_Reset(list, frame->allocator, NULL)))
        return false;
    reset_pages(&frame->pages, false);
    ID3D12DescriptorHeap *heaps[] = { srv, samplers };
    ID3D12GraphicsCommandList_SetDescriptorHeaps(list, 2, heaps);
    ID3D12GraphicsCommandList_SetGraphicsRootSignature(list, root);
    ID3D12GraphicsCommandList_IASetPrimitiveTopology(list, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    return true;
}

static UINT row_pitch(int w) { return (w * 4 + 255) & ~255u; }

static D3D12_TEXTURE_COPY_LOCATION footprint(Buffer b, size_t at, int w, int h) {
    return (D3D12_TEXTURE_COPY_LOCATION){ .pResource = b,
                                          .Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
                                          .PlacedFootprint = { at, { DXGI_FORMAT_R8G8B8A8_UNORM, w, h, 1, row_pitch(w) } } };
}

bool rb_upload(Image *img, const void *pixels, int w, int y, int h) {
    size_t at, stride = row_pitch(w);
    Page *p = reserve(&frame->pages, stride * h, D3D12_TEXTURE_DATA_PLACEMENT_ALIGNMENT, &at);
    if (!p) return false;
    for (int r = 0; r < h; r++)
        SDL_memcpy(p->data + at + r * stride, (const uint8_t *)pixels + (size_t)r * w * 4, w * 4);
    transition(img, D3D12_RESOURCE_STATE_COPY_DEST);
    D3D12_TEXTURE_COPY_LOCATION src = footprint(p->buffer, at, w, h), dst = { .pResource = img->resource };
    ID3D12GraphicsCommandList_CopyTextureRegion(list, &dst, 0, y, 0, &src, NULL);
    transition(img, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
    return true;
}

static void target_begin(Image *img, int w, int h, const float *clear) {
    transition(img, D3D12_RESOURCE_STATE_RENDER_TARGET);
    D3D12_CPU_DESCRIPTOR_HANDLE handle = cpu(rtv, img->index);
    ID3D12GraphicsCommandList_OMSetRenderTargets(list, 1, &handle, FALSE, NULL);
    if (clear) ID3D12GraphicsCommandList_ClearRenderTargetView(list, handle, clear, 0, NULL);
    D3D12_VIEWPORT view = { 0, 0, w, h, 0, 1 };
    D3D12_RECT rect = { 0, 0, w, h };
    ID3D12GraphicsCommandList_RSSetViewports(list, 1, &view);
    ID3D12GraphicsCommandList_RSSetScissorRects(list, 1, &rect);
}

void rb_pass(int i, Image *dst, int w, int h, Image **inputs, int count) {
    target_begin(dst, w, h, NULL);
    ID3D12GraphicsCommandList_SetPipelineState(list, pipes[i]);
    for (int j = 0; j < count; j++)
        ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(list, j, gpu(srv, inputs[j]->index));
    ID3D12GraphicsCommandList_DrawInstanced(list, 3, 1, 0, 0);
    transition(dst, D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE);
}

void rb_frame_size(int *w, int *h) {
    *w = rb_w;
    *h = rb_h;
}

bool rb_begin(int w, int h, const float size[4], const float clear[4], const Vertex *verts, size_t vb, const uint32_t *indices,
              size_t ib) {
    rb_nv_mark(RB_SIM_END);
    rb_nv_mark(RB_SUBMIT_START);
    if (w != rb_w || h != rb_h) {
        rb_idle();
        for (int i = 0; i < RB_FRAMES; i++)
            RELEASE(backs[i].resource);
        if (FAILED(IDXGISwapChain3_ResizeBuffers(rb_chain, RB_FRAMES, w, h, DXGI_FORMAT_R8G8B8A8_UNORM,
                                                 rb_tearing ? DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING : 0)))
            return false;
        rb_w = w;
        rb_h = h;
    }
    UINT index = IDXGISwapChain3_GetCurrentBackBufferIndex(rb_chain);
    screen = &backs[index];
    if (!screen->resource) {
        if (FAILED(IDXGISwapChain3_GetBuffer(rb_chain, index, &IID_ID3D12Resource, (void **)&screen->resource))) return false;
        screen->index = CAPACITY + index;
        ID3D12Device_CreateRenderTargetView(rb_dev, screen->resource, NULL, cpu(rtv, screen->index));
    }
    if (vb && ib) {
        size_t at;
        Page *p = reserve(&frame->pages, vb + ib, 4, &at);
        if (!p) return false;
        SDL_memcpy(p->data + at, verts, vb);
        SDL_memcpy(p->data + at + vb, indices, ib);
        D3D12_GPU_VIRTUAL_ADDRESS addr = ID3D12Resource_GetGPUVirtualAddress(p->buffer) + at;
        D3D12_VERTEX_BUFFER_VIEW v = { addr, (UINT)vb, sizeof(Vertex) };
        D3D12_INDEX_BUFFER_VIEW ix = { addr + vb, (UINT)ib, DXGI_FORMAT_R32_UINT };
        ID3D12GraphicsCommandList_IASetVertexBuffers(list, 0, 1, &v);
        ID3D12GraphicsCommandList_IASetIndexBuffer(list, &ix);
    }
    ID3D12GraphicsCommandList_SetGraphicsRoot32BitConstants(list, 4, 4, size, 0);
    target_begin(screen, w, h, clear);
    return true;
}

void rb_draw(int i, Image *img, int nearest, SDL_Rect clip, uint32_t first, uint32_t count) {
    D3D12_RECT rect = { clip.x, clip.y, clip.x + clip.w, clip.y + clip.h };
    ID3D12GraphicsCommandList_SetPipelineState(list, pipes[i]);
    ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(list, 0, gpu(srv, img->index));
    ID3D12GraphicsCommandList_SetGraphicsRootDescriptorTable(list, 3, gpu(samplers, nearest));
    ID3D12GraphicsCommandList_RSSetScissorRects(list, 1, &rect);
    ID3D12GraphicsCommandList_DrawIndexedInstanced(list, count, 1, first, 0, 0);
}

bool rb_end(bool hold) {
    if (hold) {
        rb_idle();
        RELEASE(readback);
        pitch = row_pitch(rb_w);
        readback = buffer((size_t)pitch * rb_h, false);
        if (readback) {
            transition(screen, D3D12_RESOURCE_STATE_COPY_SOURCE);
            D3D12_TEXTURE_COPY_LOCATION dst = footprint(readback, 0, rb_w, rb_h), src = { .pResource = screen->resource };
            ID3D12GraphicsCommandList_CopyTextureRegion(list, &dst, 0, 0, 0, &src, NULL);
        }
    }
    transition(screen, D3D12_RESOURCE_STATE_PRESENT);
    if (FAILED(ID3D12GraphicsCommandList_Close(list))) return false;
    ID3D12CommandList *commands = (ID3D12CommandList *)list;
    ID3D12CommandQueue_ExecuteCommandLists(queue, 1, &commands);
    frame->fence = ++serial;
    return SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, serial));
}

bool rb_read_pixels(int w, int h, void *rgba) {
    bool ok = false;
    uint8_t *pixels = NULL;
    if (readback && w == rb_w && h == rb_h && wait_for(frame->fence) &&
        SUCCEEDED(ID3D12Resource_Map(readback, 0, NULL, (void **)&pixels))) {
        for (int y = 0; y < h; y++)
            SDL_memcpy((uint8_t *)rgba + (size_t)y * w * 4, pixels + (size_t)y * pitch, w * 4);
        ID3D12Resource_Unmap(readback, 0, NULL);
        ok = true;
    }
    rb_present();
    return ok;
}
