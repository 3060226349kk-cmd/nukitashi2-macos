#include "render/hlsl_glsl.h"

#include <map>
#include <regex>
#include <set>

namespace artc {
namespace {

// Replace every `name(...)` call, optionally renaming it and appending extra
// arguments before the closing parenthesis. Parentheses are balanced.
std::string ReplaceCall(const std::string &src, const std::string &name,
                        const std::string &replacement, const std::string &extraArgs) {
    std::string out;
    size_t pos = 0;
    while (pos < src.size()) {
        const size_t at = src.find(name, pos);
        if (at == std::string::npos) { out += src.substr(pos); break; }
        if (at > 0) {
            const char prev = src[at - 1];
            if (std::isalnum(static_cast<unsigned char>(prev)) || prev == '_') {
                out += src.substr(pos, at - pos + 1);
                pos = at + 1;
                continue;
            }
        }
        size_t i = at + name.size();
        while (i < src.size() && std::isspace(static_cast<unsigned char>(src[i]))) ++i;
        if (i >= src.size() || src[i] != '(') {
            out += src.substr(pos, at - pos + 1);
            pos = at + 1;
            continue;
        }
        out += src.substr(pos, at - pos);
        out += replacement;
        size_t depth = 0;
        size_t j = i;
        for (; j < src.size(); ++j) {
            if (src[j] == '(') ++depth;
            else if (src[j] == ')') { --depth; if (depth == 0) break; }
        }
        if (j >= src.size()) { out += src.substr(at + name.size()); return out; }
        out += src.substr(i, j - i);
        if (!extraArgs.empty()) out += extraArgs;
        out += ')';
        pos = j + 1;
    }
    return out;
}

std::string ReplaceWord(const std::string &src, const std::string &word,
                        const std::string &replacement) {
    return std::regex_replace(src, std::regex("\\b" + word + "\\b"), replacement);
}

std::string Trim(const std::string &s) {
    const size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return {};
    const size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

// Strip every occurrence of `header_re` (whose match ends at an opening `{`)
// through its balanced closing `}` (plus optional trailing whitespace + `;`).
std::string StripBalancedBlocks(const std::string &src, const std::regex &header_re) {
    std::string cur = src;
    std::smatch m;
    while (std::regex_search(cur, m, header_re)) {
        const size_t start = static_cast<size_t>(m.position());
        const size_t brace = start + static_cast<size_t>(m.length()) - 1;
        size_t depth = 0;
        size_t j = brace;
        for (; j < cur.size(); ++j) {
            if (cur[j] == '{') ++depth;
            else if (cur[j] == '}') {
                --depth;
                if (depth == 0) { ++j; break; }
            }
        }
        while (j < cur.size() && (cur[j] == ' ' || cur[j] == '\t')) ++j;
        if (j < cur.size() && cur[j] == ';') ++j;
        cur.erase(start, j - start);
    }
    return cur;
}

bool LooksLikeSm4(const std::string &source) {
    return source.find("Texture2D") != std::string::npos ||
           source.find("SamplerState") != std::string::npos ||
           source.find("cbuffer") != std::string::npos ||
           source.find("SV_TARGET") != std::string::npos;
}

bool LooksLikeD3d9Fx(const std::string &source) {
    return source.find("sampler_state") != std::string::npos ||
           source.find("technique ") != std::string::npos ||
           source.find("technique\t") != std::string::npos ||
           std::regex_search(source, std::regex(R"(\bvoid\s+ps\s*\()"));
}

std::string FlattenCbuffers(const std::string &src) {
    static const std::regex block(
        R"(cbuffer\s+\w+\s*(?::\s*register\s*\(\s*\w+\s*\))?\s*\{([^}]*)\}\s*;)");
    std::string out;
    size_t pos = 0;
    for (std::sregex_iterator it(src.begin(), src.end(), block), end; it != end; ++it) {
        out += src.substr(pos, size_t(it->position()) - pos);
        const std::string body = std::regex_replace(
            (*it)[1].str(), std::regex(R"(//[^\n]*)"), "");
        size_t start = 0;
        while (start <= body.size()) {
            const size_t semi = body.find(';', start);
            std::string decl = body.substr(
                start, semi == std::string::npos ? std::string::npos : semi - start);
            decl = Trim(decl);
            if (!decl.empty()) out += "uniform " + decl + ";\n";
            if (semi == std::string::npos) break;
            start = semi + 1;
        }
        pos = size_t(it->position() + it->length());
    }
    out += src.substr(pos);
    return out;
}

// Promote bare top-level HLSL parameter declarations (`float alpha;`,
// `float weights[8];`) outside `{...}` into `uniform ...;`.
std::string PromoteTopLevelUniforms(const std::string &src) {
    static const std::regex bare_decl(
        R"(^([ \t]*)(float(?:[234](?:x[234])?)?|half(?:[234])?|int(?:[234])?|bool(?:[234])?)\s+([A-Za-z_]\w*(?:\s*\[\s*\d+\s*\])?)\s*;(.*)$)");
    std::string out;
    int brace_depth = 0;
    size_t pos = 0;
    while (pos < src.size()) {
        const size_t nl = src.find('\n', pos);
        const std::string line = (nl == std::string::npos) ? src.substr(pos) : src.substr(pos, nl - pos);
        std::smatch m;
        if (brace_depth == 0 && std::regex_match(line, m, bare_decl)) {
            out += m[1].str() + "uniform " + m[2].str() + " " + m[3].str() + ";" + m[4].str();
        } else {
            out += line;
        }
        if (nl != std::string::npos) out += '\n';
        for (char c : line) {
            if (c == '{') ++brace_depth;
            else if (c == '}') brace_depth = std::max(0, brace_depth - 1);
        }
        if (nl == std::string::npos) break;
        pos = nl + 1;
    }
    return out;
}

// Expand HLSL-style scalar-to-vec2/3/4 assignments (`fore = 0.0f;` -> `fore = vec4(0.0);`).
std::string ExpandScalarVec4Assigns(const std::string &src) {
    static const std::regex vec_decl(R"(\b(vec[234])\s+([A-Za-z_]\w*)\b)");
    std::map<std::string, std::string> vec_vars;
    for (std::sregex_iterator it(src.begin(), src.end(), vec_decl), end; it != end; ++it) {
        vec_vars[(*it)[2].str()] = (*it)[1].str();
    }
    std::string out = src;
    for (const auto &kv : vec_vars) {
        const std::regex assign_re(
            "\\b" + kv.first + R"(\s*=\s*([+-]?(?:\d+\.\d*|\.\d+|\d+)(?:[eE][+-]?\d+)?)[fF]?\s*;)");
        out = std::regex_replace(out, assign_re, kv.first + " = " + kv.second + "($1);");
    }
    // Strip remaining HLSL float literal suffixes (e.g. `0.5f`, `1.0F`) which are
    // invalid in GLSL ES 1.00.
    static const std::regex float_suffix_re(R"((\b\d+\.\d*|\.\d+|\b\d+[eE][+-]?\d+)[fF]\b)");
    out = std::regex_replace(out, float_suffix_re, "$1");
    return out;
}

void InjectVaryingCoords(std::string &s) {
    if (s.find("varying vec2 resultCoord1") == std::string::npos) {
        const size_t line = s.rfind("#version", 0) == 0 ? s.find('\n') : std::string::npos;
        s.insert(line == std::string::npos ? 0 : line + 1,
                 "varying vec2 resultCoord0;\nvarying vec2 resultCoord1;\n");
    }
}

} // namespace

bool LooksLikeHlsl(const std::string &source) {
    return LooksLikeSm4(source) ||
           LooksLikeD3d9Fx(source) ||
           source.find("register(") != std::string::npos ||
           source.find(" register ") != std::string::npos ||
           source.find("tex2D") != std::string::npos ||
           std::regex_search(source, std::regex(R"((?:float4|half4)\s+ps\s*\()"));
}

std::string TranslateHlslToGlsl(const std::string &source) {
    std::string s = source;

    // 0a) D3D9 Effect (.fx/.hlsl) files: strip vs() & technique{}, convert
    //     `texture name;` + `sampler_state`, promote bare top-level uniforms,
    //     and rewrite `void ps(..., out float4 result : COLOR0)` to `void main()`.
    if (LooksLikeD3d9Fx(source)) {
        s = StripBalancedBlocks(s, std::regex(R"(\bvoid\s+vs\s*\([^{]*\{)"));
        s = StripBalancedBlocks(s, std::regex(R"(\btechnique\s+\w*\s*\{)"));
        s = StripBalancedBlocks(s, std::regex(R"(\bsampler(?:2D)?\s+\w+\s*=\s*sampler_state\s*\{)"));
        s = std::regex_replace(s, std::regex(R"(\btexture\s+(\w+)\s*;)"), "uniform sampler2D $1;");
        s = PromoteTopLevelUniforms(s);
        InjectVaryingCoords(s);

        const std::regex fx_ps_re(
            R"(\bvoid\s+ps\s*\(\s*float2\s+(\w+)\s*:\s*TEXCOORD0\s*,\s*float2\s+(\w+)\s*:\s*TEXCOORD1\s*,\s*out\s+(?:float4|half4)\s+(\w+)\s*:\s*COLOR0?\s*\)\s*\{)");
        std::smatch pm;
        if (std::regex_search(s, pm, fx_ps_re)) {
            const std::string tc0 = pm[1].str();
            const std::string tc1 = pm[2].str();
            const std::string out_var = pm[3].str();
            const size_t start = static_cast<size_t>(pm.position());
            const size_t open_brace = start + static_cast<size_t>(pm.length()) - 1;
            size_t depth = 0, close_brace = open_brace;
            for (; close_brace < s.size(); ++close_brace) {
                if (s[close_brace] == '{') ++depth;
                else if (s[close_brace] == '}') {
                    --depth;
                    if (depth == 0) break;
                }
            }
            if (close_brace < s.size()) {
                s.insert(close_brace, "\n    gl_FragColor = " + out_var + ";\n");
                const std::string replacement =
                    "void main() {\n    vec2 " + tc0 + " = resultCoord0;\n    vec2 " +
                    tc1 + " = resultCoord1;\n    vec4 " + out_var + " = vec4(0.0);\n";
                s.replace(start, open_brace - start + 1, replacement);
            }
        }
    }

    // 0b) SM4 (D3D10/11) shaders: structs, cbuffers, Texture2D/SamplerState and
    //     the struct-parameter entry point.
    if (LooksLikeSm4(source)) {
        s = std::regex_replace(s, std::regex(R"(struct\s+\w+\s*\{[^}]*\}\s*;)"), "");
        s = FlattenCbuffers(s);
        s = std::regex_replace(
            s, std::regex(R"([ \t]*SamplerState\s+\w+\s*:[^;\n]*;)"), "");
        InjectVaryingCoords(s);
        s = std::regex_replace(
            s,
            std::regex(R"((?:Texture2D|Texture3D|TextureCube)\s+(\w+)\s*:\s*register\s*\(\s*\w+\s*\)\s*;)"),
            "uniform sampler2D $1;");
        s = std::regex_replace(s, std::regex(R"((\w+)\.Sample\s*\(\s*\w+\s*,)"),
                               "texture2D($1,");
        const std::regex entry(
            R"((?:float4|half4|vec4)\s+main\s*\(\s*\w+\s+(\w+)\s*\)\s*:[^{]*\{)");
        std::smatch m;
        if (std::regex_search(s, m, entry)) {
            const std::string var = m[1].str();
            s = std::regex_replace(
                s, entry,
                "struct ArtcVsOut {\n    float4 position;\n    float2 texCoord0;\n"
                "    float2 texCoord1;\n};\nvoid main() {\n    ArtcVsOut " +
                    var + ";\n    " + var + ".position = vec4(0.0);\n    " + var +
                    ".texCoord0 = resultCoord0;\n    " + var +
                    ".texCoord1 = resultCoord1;\n");
        }
    }

    // 1) `sampler2D name : register(s0);` -> `uniform sampler2D name;`
    s = std::regex_replace(
        s, std::regex(R"((\w+)\s+(\w+)\s*:\s*register\s*\(\s*\w+\s*\)\s*;)"),
        "uniform $1 $2;");
    s = std::regex_replace(s, std::regex(R"(\s*:\s*register\s*\(\s*\w+\s*\))"), "");

    // 2) SM2/SM3 `float4 ps(float2 uv : TEXCOORD0) : COLOR` -> `void main()`.
    std::smatch m;
    const std::regex ps_re(
        R"((?:float4|half4|vec4)\s+ps\s*\(\s*\w*\s+(\w+)[^)]*\)[^{]*\{)");
    if (std::regex_search(s, m, ps_re)) {
        const std::string uvName = m[1].str();
        InjectVaryingCoords(s);
        s = std::regex_replace(s, ps_re, "void main() {\n    vec2 " + uvName + " = resultCoord1;\n");
    } else if (!LooksLikeD3d9Fx(source)) {
        s = std::regex_replace(s, std::regex(R"(\bps\s*\()"), "main(");
    }

    // 3) texture sampling and sampler aliases.
    s = ReplaceCall(s, "tex2D", "texture2D", "");
    s = ReplaceWord(s, "samplerFore", "textureFore");
    s = ReplaceWord(s, "samplerBack", "textureBack");
    s = ReplaceWord(s, "samplerMask", "textureMask");
    s = ReplaceWord(s, "samplerUser", "textureUser");

    // 4) type keywords (longest first so float4x4 wins over float4).
    s = ReplaceWord(s, "float4x4", "mat4");
    s = ReplaceWord(s, "float3x3", "mat3");
    s = ReplaceWord(s, "float2x2", "mat2");
    s = ReplaceWord(s, "float4", "vec4");
    s = ReplaceWord(s, "float3", "vec3");
    s = ReplaceWord(s, "float2", "vec2");
    s = ReplaceWord(s, "half4", "vec4");
    s = ReplaceWord(s, "half3", "vec3");
    s = ReplaceWord(s, "half2", "vec2");
    s = ReplaceWord(s, "half", "float");
    s = ReplaceWord(s, "fixed4", "vec4");
    s = ReplaceWord(s, "fixed3", "vec3");
    s = ReplaceWord(s, "fixed2", "vec2");
    s = ReplaceWord(s, "fixed", "float");

    // 5) intrinsics.
    s = ReplaceCall(s, "saturate", "clamp", ", 0.0, 1.0");
    s = ReplaceCall(s, "lerp", "mix", "");
    s = ReplaceCall(s, "frac", "fract", "");
    s = ReplaceCall(s, "fmod", "mod", "");
    s = ReplaceCall(s, "atan2", "atan", "");

    // 6) `return expr;` -> `gl_FragColor = expr;` (SM2/SM4 return value).
    if (!LooksLikeD3d9Fx(source)) {
        s = std::regex_replace(s, std::regex(R"(\breturn\b)"), "gl_FragColor =");
    }

    // 7) Expand HLSL scalar-to-vec4 assignments (`fore = 0.0;` -> `fore = vec4(0.0);`).
    s = ExpandScalarVec4Assigns(s);

    // 8) GLSL ES rejects implicit int->float conversion in binary `*` / `/`
    //    expressions (e.g. D3D9 blur shaders: `width * i`, `height * -i`).
    //    Cast int variables to float(...) whenever multiplied/divided with a
    //    declared scalar float variable.
    {
        static const std::regex float_decl(R"(\bfloat\s+([A-Za-z_]\w*)\s*[;=,])");
        static const std::regex int_decl(R"(\bint\s+([A-Za-z_]\w*)\b)");
        std::set<std::string> float_vars, int_vars;
        for (std::sregex_iterator it(s.begin(), s.end(), float_decl), end; it != end; ++it)
            float_vars.insert((*it)[1].str());
        for (std::sregex_iterator it(s.begin(), s.end(), int_decl), end; it != end; ++it)
            int_vars.insert((*it)[1].str());
        for (const auto &fv : float_vars) {
            for (const auto &iv : int_vars) {
                const std::regex lhs_re("\\b(" + fv + R"()\s*([*/])\s*([+-]?)\s*\b()" + iv + R"()\b)");
                s = std::regex_replace(s, lhs_re, "$1 $2 $3float($4)");
                const std::regex rhs_re(R"(\b()" + iv + R"()\b\s*([*/])\s*\b()" + fv + R"()\b)");
                s = std::regex_replace(s, rhs_re, "float($1) $2 $3");
            }
        }
    }

    return s;
}

} // namespace artc
