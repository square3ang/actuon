#include <SDL3/SDL.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include "render_backend.h"

static SDL_MetalView rb_view;
static CAMetalLayer *rb_layer;
static id<CAMetalDrawable> rb_drawable;
static id<MTLCommandQueue> queue;
static id<MTLCommandBuffer> cmd, pending[RB_FRAMES];
static id<MTLRenderCommandEncoder> encoder;
static id<MTLRenderPipelineState> pipes[RB_MERGE + 1];
static id<MTLSamplerState> samplers[2];
static id<MTLBuffer> geometry[RB_FRAMES];
static NSUInteger index_offset;
static int slot;
struct Image {
    void *texture;
};

static id<MTLTexture> texture(Image *img) { return (__bridge id<MTLTexture>)img->texture; }

SDL_WindowFlags rb_window_flags(void) { return SDL_WINDOW_METAL; }

bool rb_setup(SDL_Window *win) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) return false;
    rb_view = SDL_Metal_CreateView(win);
    if (!rb_view) return false;
    rb_layer = (__bridge CAMetalLayer *)SDL_Metal_GetLayer(rb_view);
    rb_layer.device = dev;
    rb_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    // The screenshot key blits from the drawable.
    rb_layer.framebufferOnly = NO;
    queue = [dev newCommandQueue];
    for (int i = 0; i < 2; i++) {
        MTLSamplerDescriptor *desc = [MTLSamplerDescriptor new];
        desc.minFilter = desc.magFilter = i ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
        samplers[i] = [dev newSamplerStateWithDescriptor:desc];
    }
    if (rb_layer && queue && samplers[0] && samplers[1]) return true;
    rb_shutdown();
    return false;
}

int rb_limit(void) { return 16384; }
void rb_set_reflex(int mode) { (void)mode; }

void rb_idle(void) {
    cmd = nil;
    for (int i = 0; i < RB_FRAMES; i++)
        [pending[i] waitUntilCompleted];
}

void rb_shutdown(void) {
    for (int i = 0; i < RB_FRAMES; i++) {
        pending[i] = nil;
        geometry[i] = nil;
    }
    for (int i = 0; i <= RB_MERGE; i++)
        pipes[i] = nil;
    samplers[0] = samplers[1] = nil;
    queue = nil;
    rb_drawable = nil;
    rb_layer = nil;
    SDL_Metal_DestroyView(rb_view);
}

static id<MTLFunction> compile(Shader shader) {
    NSError *error = nil;
    NSString *src = [NSString stringWithUTF8String:(const char *)shader.data];
    id<MTLLibrary> lib = [rb_layer.device newLibraryWithSource:src options:nil error:&error];
    if (!lib) SDL_Log("Metal shader: %s", error.localizedDescription.UTF8String);
    return [lib newFunctionWithName:@"main0"];
}

bool rb_pipeline(int i, Shader vs, Shader fs) {
    @autoreleasepool {
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = compile(vs);
        desc.fragmentFunction = compile(fs);
        if (!desc.vertexFunction || !desc.fragmentFunction) return false;
        MTLRenderPipelineColorAttachmentDescriptor *color = desc.colorAttachments[0];
        if (i < RB_FIRST_PASS) {
            MTLVertexDescriptor *v = [MTLVertexDescriptor new];
            for (int j = 0; j < 3; j++) {
                v.attributes[j].bufferIndex = 1;
                v.attributes[j].offset = j * 8;
                v.attributes[j].format = j == 2 ? MTLVertexFormatUChar4Normalized : MTLVertexFormatFloat2;
            }
            v.layouts[1].stride = sizeof(Vertex);
            desc.vertexDescriptor = v;
            color.pixelFormat = rb_layer.pixelFormat;
            color.blendingEnabled = YES;
            color.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
            color.sourceAlphaBlendFactor = i == RB_ADD ? MTLBlendFactorZero : MTLBlendFactorOne;
            color.destinationRGBBlendFactor = color.destinationAlphaBlendFactor =
                i == RB_ADD ? MTLBlendFactorOne : MTLBlendFactorOneMinusSourceAlpha;
        } else
            color.pixelFormat = i == RB_MERGE ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRGBA16Float;
        NSError *error = nil;
        pipes[i] = [rb_layer.device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!pipes[i]) SDL_Log("Metal pipeline: %s", error.localizedDescription.UTF8String);
        return pipes[i] != nil;
    }
}

Image *rb_new_image(int w, int h, bool target, bool half) {
    @autoreleasepool {
        MTLPixelFormat fmt = half ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = MTLTextureUsageShaderRead | (target ? MTLTextureUsageRenderTarget : 0);
        id<MTLTexture> tex = [rb_layer.device newTextureWithDescriptor:d];
        if (!tex) return NULL;
        Image *img = SDL_malloc(sizeof *img);
        if (img) img->texture = (__bridge_retained void *)tex;
        return img;
    }
}

void rb_destroy(Image *img) {
    (void)(__bridge_transfer id<MTLTexture>)img->texture;
    SDL_free(img);
}

bool rb_start(int index) {
    @autoreleasepool {
        slot = index;
        [pending[slot] waitUntilCompleted];
        pending[slot] = nil;
        cmd = [queue commandBuffer];
        return cmd != nil;
    }
}

bool rb_upload(Image *img, const void *pixels, int w, int y, int h) {
    @autoreleasepool {
        NSUInteger bytes = (NSUInteger)w * h * 4;
        id<MTLBuffer> src = [rb_layer.device newBufferWithBytes:pixels length:bytes options:MTLResourceStorageModeShared];
        if (!src) return false;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        [blit copyFromBuffer:src
                   sourceOffset:0
              sourceBytesPerRow:w * 4
            sourceBytesPerImage:bytes
                     sourceSize:MTLSizeMake(w, h, 1)
                      toTexture:texture(img)
               destinationSlice:0
               destinationLevel:0
              destinationOrigin:MTLOriginMake(0, y, 0)];
        [blit endEncoding];
        return blit != nil;
    }
}

static id<MTLRenderCommandEncoder> begin(id<MTLTexture> dst, const float *clear) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    color.texture = dst;
    color.loadAction = clear ? MTLLoadActionClear : MTLLoadActionDontCare;
    if (clear) color.clearColor = MTLClearColorMake(clear[0], clear[1], clear[2], 1);
    color.storeAction = MTLStoreActionStore;
    return [cmd renderCommandEncoderWithDescriptor:pass];
}

void rb_pass(int i, Image *dst, int w, int h, Image **inputs, int count) {
    (void)w;
    (void)h;
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = begin(texture(dst), NULL);
        [e setRenderPipelineState:pipes[i]];
        for (int j = 0; j < count; j++)
            [e setFragmentTexture:texture(inputs[j]) atIndex:j];
        if (i == RB_MERGE) [e setFragmentSamplerState:samplers[0] atIndex:2];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
    }
}

bool rb_begin(int w, int h, const float size[4], const float clear[4], const Vertex *verts, size_t vb, const uint32_t *indices,
              size_t ib) {
    @autoreleasepool {
        if (vb + ib > geometry[slot].length) {
            geometry[slot] = [rb_layer.device newBufferWithLength:2 * (vb + ib) options:MTLResourceStorageModeShared];
            if (!geometry[slot]) return false;
        }
        rb_layer.drawableSize = CGSizeMake(w, h);
        rb_drawable = [rb_layer nextDrawable];
        if (!rb_drawable) return false;
        encoder = begin(rb_drawable.texture, clear);
        [encoder setVertexBytes:size length:16 atIndex:0];
        if (vb && ib) {
            index_offset = vb;
            uint8_t *ptr = geometry[slot].contents;
            SDL_memcpy(ptr, verts, vb);
            SDL_memcpy(ptr + vb, indices, ib);
            [encoder setVertexBuffer:geometry[slot] offset:0 atIndex:1];
        }
        return encoder != nil;
    }
}

void rb_draw(int i, Image *img, int nearest, SDL_Rect box, uint32_t first, uint32_t count) {
    [encoder setRenderPipelineState:pipes[i]];
    [encoder setFragmentTexture:texture(img) atIndex:0];
    [encoder setFragmentSamplerState:samplers[nearest] atIndex:1];
    [encoder setScissorRect:(MTLScissorRect){ box.x, box.y, box.w, box.h }];
    [encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                        indexCount:count
                         indexType:MTLIndexTypeUInt32
                       indexBuffer:geometry[slot]
                 indexBufferOffset:index_offset + 4 * (NSUInteger)first];
}

bool rb_end(bool hold) {
    [encoder endEncoding];
    encoder = nil;
    if (!hold) [cmd presentDrawable:rb_drawable];
    [cmd commit];
    pending[slot] = cmd;
    cmd = nil;
    return true;
}

void rb_set_vsync(int mode) { rb_layer.displaySyncEnabled = mode == 1; }

void rb_wait_frame(void) {}

void rb_present(void) { rb_drawable = nil; }

void rb_frame_size(int *w, int *h) {
    if (!rb_drawable) return;
    *w = (int)rb_drawable.texture.width;
    *h = (int)rb_drawable.texture.height;
}

// Presents as well, as on the other backends.
bool rb_read_pixels(int w, int h, void *rgba) {
    @autoreleasepool {
        id<MTLTexture> tex = rb_drawable.texture;
        NSUInteger pitch = (NSUInteger)w * 4;
        id<MTLBuffer> buf = [rb_layer.device newBufferWithLength:pitch * h options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        bool fits = tex && buf && (int)tex.width == w && (int)tex.height == h;
        if (fits) {
            id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
            [blit copyFromTexture:tex
                             sourceSlice:0
                             sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(w, h, 1)
                                toBuffer:buf
                       destinationOffset:0
                  destinationBytesPerRow:pitch
                destinationBytesPerImage:pitch * h];
            [blit endEncoding];
        }
        if (rb_drawable) [cmd presentDrawable:rb_drawable];
        [cmd commit];
        [cmd waitUntilCompleted];
        rb_present();
        if (!fits || cmd.status != MTLCommandBufferStatusCompleted) return false;
        const uint8_t *src = buf.contents;
        uint8_t *out = rgba;
        for (NSUInteger i = 0; i < pitch * h; i += 4) {
            out[i] = src[i + 2];
            out[i + 1] = src[i + 1];
            out[i + 2] = src[i];
            out[i + 3] = src[i + 3];
        }
        return true;
    }
}
