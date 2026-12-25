struct _5
{
    float4 _m0;
};

struct _7
{
    float4 _m0;
    float2 _m1;
    float4 _m2;
};

cbuffer _9_8 : register(b0)
{
    _5 _8_m0 : packoffset(c0);
};


static float4 gl_Position;
static float2 _12;
static float2 _15;
static float4 _17;
static float2 _22;
static float4 _24;

struct SPIRV_Cross_Input
{
    float2 _12 : TEXCOORD0;
    float2 _15 : TEXCOORD1;
    float4 _17 : TEXCOORD2;
};

struct SPIRV_Cross_Output
{
    float2 _22 : TEXCOORD0;
    float4 _24 : TEXCOORD1;
    float4 gl_Position : SV_Position;
};

void vert_main()
{
    _7 _51 = { float4(((_12.x / _8_m0._m0.x) * 2.0f) - 1.0f, 1.0f - ((_12.y / _8_m0._m0.y) * 2.0f), 0.0f, 1.0f), _15, _17 };
    gl_Position = _51._m0;
    _22 = _51._m1;
    _24 = _51._m2;
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    _12 = stage_input._12;
    _15 = stage_input._15;
    _17 = stage_input._17;
    vert_main();
    SPIRV_Cross_Output stage_output;
    stage_output.gl_Position = gl_Position;
    stage_output._22 = _22;
    stage_output._24 = _24;
    return stage_output;
}
