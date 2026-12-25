// Sources end in a NUL, SPIR-V is read as 32-bit words.
#if defined(_WIN32)
static const uint8_t sprite_vert[] = {
#embed "shaders/sprite.vert.hlsl" suffix(, 0)
};
static const uint8_t sprite_frag[] = {
#embed "shaders/sprite.frag.hlsl" suffix(, 0)
};
static const uint8_t upscale_vert[] = {
#embed "shaders/upscale.vert.hlsl" suffix(, 0)
};
static const uint8_t upscale_frag[] = {
#embed "shaders/upscale.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_0_frag[] = {
#embed "shaders/fsrcnnx_0.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_1_frag[] = {
#embed "shaders/fsrcnnx_1.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_2_frag[] = {
#embed "shaders/fsrcnnx_2.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_3_frag[] = {
#embed "shaders/fsrcnnx_3.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_4_frag[] = {
#embed "shaders/fsrcnnx_4.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_5_frag[] = {
#embed "shaders/fsrcnnx_5.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_6_frag[] = {
#embed "shaders/fsrcnnx_6.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_7_frag[] = {
#embed "shaders/fsrcnnx_7.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_8_frag[] = {
#embed "shaders/fsrcnnx_8.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_9_frag[] = {
#embed "shaders/fsrcnnx_9.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_10_frag[] = {
#embed "shaders/fsrcnnx_10.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_11_frag[] = {
#embed "shaders/fsrcnnx_11.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_12_frag[] = {
#embed "shaders/fsrcnnx_12.frag.hlsl" suffix(, 0)
};
static const uint8_t fsrcnnx_unpack_frag[] = {
#embed "shaders/fsrcnnx_unpack.frag.hlsl" suffix(, 0)
};
#elif defined(__APPLE__)
static const uint8_t sprite_vert[] = {
#embed "shaders/sprite.vert.msl" suffix(, 0)
};
static const uint8_t sprite_frag[] = {
#embed "shaders/sprite.frag.msl" suffix(, 0)
};
static const uint8_t upscale_vert[] = {
#embed "shaders/upscale.vert.msl" suffix(, 0)
};
static const uint8_t upscale_frag[] = {
#embed "shaders/upscale.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_0_frag[] = {
#embed "shaders/fsrcnnx_0.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_1_frag[] = {
#embed "shaders/fsrcnnx_1.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_2_frag[] = {
#embed "shaders/fsrcnnx_2.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_3_frag[] = {
#embed "shaders/fsrcnnx_3.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_4_frag[] = {
#embed "shaders/fsrcnnx_4.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_5_frag[] = {
#embed "shaders/fsrcnnx_5.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_6_frag[] = {
#embed "shaders/fsrcnnx_6.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_7_frag[] = {
#embed "shaders/fsrcnnx_7.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_8_frag[] = {
#embed "shaders/fsrcnnx_8.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_9_frag[] = {
#embed "shaders/fsrcnnx_9.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_10_frag[] = {
#embed "shaders/fsrcnnx_10.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_11_frag[] = {
#embed "shaders/fsrcnnx_11.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_12_frag[] = {
#embed "shaders/fsrcnnx_12.frag.msl" suffix(, 0)
};
static const uint8_t fsrcnnx_unpack_frag[] = {
#embed "shaders/fsrcnnx_unpack.frag.msl" suffix(, 0)
};
#else
_Alignas(4) static const uint8_t sprite_vert[] = {
#embed "shaders/sprite.vert.spv"
};
_Alignas(4) static const uint8_t sprite_frag[] = {
#embed "shaders/sprite.frag.spv"
};
_Alignas(4) static const uint8_t upscale_vert[] = {
#embed "shaders/upscale.vert.spv"
};
_Alignas(4) static const uint8_t upscale_frag[] = {
#embed "shaders/upscale.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_0_frag[] = {
#embed "shaders/fsrcnnx_0.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_1_frag[] = {
#embed "shaders/fsrcnnx_1.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_2_frag[] = {
#embed "shaders/fsrcnnx_2.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_3_frag[] = {
#embed "shaders/fsrcnnx_3.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_4_frag[] = {
#embed "shaders/fsrcnnx_4.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_5_frag[] = {
#embed "shaders/fsrcnnx_5.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_6_frag[] = {
#embed "shaders/fsrcnnx_6.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_7_frag[] = {
#embed "shaders/fsrcnnx_7.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_8_frag[] = {
#embed "shaders/fsrcnnx_8.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_9_frag[] = {
#embed "shaders/fsrcnnx_9.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_10_frag[] = {
#embed "shaders/fsrcnnx_10.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_11_frag[] = {
#embed "shaders/fsrcnnx_11.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_12_frag[] = {
#embed "shaders/fsrcnnx_12.frag.spv"
};
_Alignas(4) static const uint8_t fsrcnnx_unpack_frag[] = {
#embed "shaders/fsrcnnx_unpack.frag.spv"
};
#endif
