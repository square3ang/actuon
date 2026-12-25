Texture2D<float4> _6 : register(t0);

static float4 gl_FragCoord;
static float4 _36;

struct SPIRV_Cross_Input
{
    float4 gl_FragCoord : SV_Position;
};

struct SPIRV_Cross_Output
{
    float4 _36 : SV_Target0;
};

int2 _10(int2 _12, int2 _13)
{
    bool2 _19 = bool2(_13.x == int2(0, 0).x, _13.y == int2(0, 0).y);
    bool2 _24 = bool2(_12.x == int2(int(0x80000000), int(0x80000000)).x, _12.y == int2(int(0x80000000), int(0x80000000)).y);
    bool2 _25 = bool2(_13.x == int2(-1, -1).x, _13.y == int2(-1, -1).y);
    bool2 _26 = bool2(_24.x && _25.x, _24.y && _25.y);
    bool2 _27 = bool2(_19.x || _26.x, _19.y || _26.y);
    return _12 / int2(_27.x ? int2(1, 1).x : _13.x, _27.y ? int2(1, 1).y : _13.y);
}

void frag_main()
{
    int2 _53 = int2(clamp(gl_FragCoord.xy, (-2147483648.0f).xx, 2147483520.0f.xx));
    _36 = float4(clamp(_6.Load(int3(_10(_53, int2(2, 2)), 0))[((_53.x & 1) * 2) + (_53.y & 1)], 0.0f, 1.0f), 0.0f, 0.0f, 1.0f);
}

SPIRV_Cross_Output main(SPIRV_Cross_Input stage_input)
{
    gl_FragCoord = stage_input.gl_FragCoord;
    gl_FragCoord.w = 1.0 / gl_FragCoord.w;
    frag_main();
    SPIRV_Cross_Output stage_output;
    stage_output._36 = _36;
    return stage_output;
}
