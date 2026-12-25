Texture2D<float4> _8 : register(t0);
Texture2D<float4> _10 : register(t1);
SamplerState _11 : register(s2);

static float4 gl_FragCoord;
static float4 _17;

struct SPIRV_Cross_Input
{
    float4 gl_FragCoord : SV_Position;
};

struct SPIRV_Cross_Output
{
    float4 _17 : SV_Target0;
};

uint2 spvTextureSize(Texture2D<float4> Tex, uint Level, out uint Param)
{
    uint2 ret;
    Tex.GetDimensions(Level, ret.x, ret.y, Param);
    return ret;
}

void frag_main()
{
    uint _40_dummy_parameter;
    float3 _46 = _10.Sample(_11, gl_FragCoord.xy / float2(spvTextureSize(_8, 0u, _40_dummy_parameter))).xyz;
    _17 = float4(clamp(_46 + (_8.Load(int3(int2(clamp(gl_FragCoord.xy, (-2147483648.0f).xx, 2147483520.0f.xx)), 0)).x - dot(_46, float3(0.2125999927520751953125f, 0.715200006961822509765625f, 0.072200000286102294921875f))).xxx, 0.0f.xxx, 1.0f.xxx), 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_FragCoord = stage_input.gl_FragCoord;
    gl_FragCoord.w = 1.0 / gl_FragCoord.w;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output._17 = _17;
    return stage_output;
}
