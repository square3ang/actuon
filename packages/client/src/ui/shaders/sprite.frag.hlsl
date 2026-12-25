Texture2D<float4> _8 : register(t0);
SamplerState _10 : register(s1);

static float2 _13;
static float4 _16;
static float4 _19;

struct SPIRV_Cross_Input
{
    float2 _13 : TEXCOORD0;
    float4 _16 : TEXCOORD1;
};

struct SPIRV_Cross_Output
{
    float4 _19 : SV_Target0;
};

void frag_main()
{
    float4 _29 = _8.Sample(_10, _13);
    float4 _30 = _29 * _16;
    bool4 _36 = (_13.x < (-0.5f)).xxxx;
    _19 = float4(_36.x ? _16.x : _30.x, _36.y ? _16.y : _30.y, _36.z ? _16.z : _30.z, _36.w ? _16.w : _30.w);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    _13 = stage_input._13;
    _16 = stage_input._16;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output._19 = _19;
    return stage_output;
}
