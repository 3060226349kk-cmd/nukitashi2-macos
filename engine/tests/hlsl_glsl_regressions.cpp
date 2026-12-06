// hlsl_glsl_regressions.cpp — Artemis HLSL-subset -> GLSL translation.

#include "render/hlsl_glsl.h"

#include <iostream>
#include <string>

namespace {

int g_failures = 0;
void Check(bool ok, const std::string &what) {
    if (!ok) { ++g_failures; std::cerr << "FAIL: " << what << "\n"; }
}
bool Has(const std::string &s, const std::string &needle) {
    return s.find(needle) != std::string::npos;
}

void TestTranslate() {
    const std::string hlsl = R"(
sampler2D samplerFore : register(s0);
sampler2D samplerMask : register(s1);

float4 ps(float2 uv : TEXCOORD0) : COLOR
{
    float4 c = tex2D(samplerFore, uv);
    float3 g = lerp(c.rgb, dot(c.rgb, float3(0.3, 0.6, 0.1)), 0.5);
    return saturate(float4(g, c.a) * colorMultiply);
}
)";
    Check(artc::LooksLikeHlsl(hlsl), "detects HLSL");
    const std::string glsl = artc::TranslateHlslToGlsl(hlsl);
    Check(Has(glsl, "uniform sampler2D textureFore;"), "register sampler -> uniform + alias");
    Check(!Has(glsl, "register"), "no register left");
    Check(Has(glsl, "void main()"), "ps -> main");
    Check(Has(glsl, "vec2 uv = resultCoord1;"), "uv bound to varying");
    Check(Has(glsl, "texture2D(textureFore"), "tex2D -> texture2D");
    Check(Has(glsl, "vec4 c"), "float4 -> vec4");
    Check(Has(glsl, "mix(c.rgb"), "lerp -> mix");
    Check(Has(glsl, "vec3(0.3, 0.6, 0.1)"), "float3 -> vec3");
    Check(Has(glsl, "clamp(") && Has(glsl, ", 0.0, 1.0)"), "saturate -> clamp");
    Check(Has(glsl, "gl_FragColor ="), "return -> gl_FragColor");
}

void TestD3d9Fx() {
    const std::string fx = R"(
texture textureBack;
texture textureFore;
texture textureMask;
sampler samplerFore = sampler_state { texture = <textureFore>; };
sampler samplerMask = sampler_state { texture = <textureMask>; };
float alpha;
float weights[8];
float width;
void vs(float4 p : POSITION, out float4 rp : POSITION) { rp = p; }
void ps(float2 texCoord0 : TEXCOORD0, float2 texCoord1 : TEXCOORD1, out float4 result : COLOR0)
{
    float4 fore = tex2D(samplerFore, texCoord1);
    float4 mask = tex2D(samplerMask, texCoord1);
    float3 tint = float3(1.0f, 0.5f, 0.25f);
    float2 ofs = float2(0.0, 0.0);
    fore = 0.0f;
    tint = 0.25f;
    ofs = 0.0;
    for (int i = 1; i < 8; i++) {
        fore += tex2D(samplerFore, texCoord1 + float2(width *  i, 0)) * weights[i];
        fore += tex2D(samplerFore, texCoord1 + float2(width * -i, 0)) * weights[i];
    }
    fore.a *= mask.a * alpha;
    result = fore;
}
technique technique0 { pass p0 { VertexShader = compile vs_2_0 vs(); PixelShader = compile ps_3_0 ps(); } }
)";
    Check(artc::LooksLikeHlsl(fx), "detects D3D9 FX HLSL");
    const std::string glsl = artc::TranslateHlslToGlsl(fx);
    Check(!Has(glsl, "sampler_state") && !Has(glsl, "technique"), "strips FX blocks");
    Check(Has(glsl, "uniform sampler2D textureFore;"), "texture -> uniform sampler2D");
    Check(Has(glsl, "uniform float alpha;") && Has(glsl, "uniform float weights[8];"), "promotes bare uniforms");
    Check(Has(glsl, "fore = vec4(0.0);"), "expands scalar-to-vec4 assignment and strips f suffix");
    Check(Has(glsl, "tint = vec3(0.25);") && Has(glsl, "ofs = vec2(0.0);"), "expands scalar-to-vec3/vec2 assignments");
    Check(Has(glsl, "vec3(1.0, 0.5, 0.25)"), "strips f suffix on float literals");
    Check(Has(glsl, "width * float(i)") && Has(glsl, "width * -float(i)"), "casts int loop operands against float");
    Check(Has(glsl, "gl_FragColor = result;"), "assigns out COLOR0 to gl_FragColor");
}

void TestNonHlslUntouched() {
    const std::string glsl = "precision highp float;\nvoid main(){gl_FragColor=vec4(1.0);}";
    Check(!artc::LooksLikeHlsl(glsl), "GLSL not detected as HLSL");
}

} // namespace

int main() {
    TestTranslate();
    TestD3d9Fx();
    TestNonHlslUntouched();
    if (g_failures == 0) std::cout << "hlsl_glsl_regressions: ok\n";
    return g_failures == 0 ? 0 : 1;
}
