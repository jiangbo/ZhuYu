@block unpack_color
// GLSL ES 3.00 / WebGL 2 缺少 unpackUnorm4x8。
vec4 unpackColor(uint value) {
    uvec4 c = uvec4(value) >> uvec4(0, 8, 16, 24);
    return vec4(c & 255u) / 255.0;
}
@end

@vs vs
layout(binding=0) uniform vs_params {
    vec4 transform; // xy 为缩放，zw 为偏移。
    vec4 textureVec; // xy 为纹理尺寸倒数，zw 为半视口像素尺寸。
};

in vec2 vertex_position; // 世界坐标中的固定变换中心
in uvec4 vertex_bytes; // x 为 RGB 倍率，y 为层号，z 为标记，w 为实例模式。
in uint vertex_radian; // 四边形为四个 UV 小数分量，其余模式为旋转弧度的位模式。
in vec2 vertex_scale; // 缩放后的绘制尺寸
in vec2 vertex_pivot; // 缩放、斜切和旋转共用的中心，归一化坐标
in uvec4 vertex_texture; // 四边形为 UV 整数部分和下方两角颜色。
in vec4 vertex_color; // 乘色
in vec4 vertex_add_color; // 加色
in vec2 vertex_skew; // 斜切弧度，分别改变两条局部轴的方向。

out vec4 color;
flat out vec3 add_color;
out vec3 uvw;
flat out uint extra;

// 对应 Vertex.Mode。片元阶段通过已有参数的符号区分形状。
const uint MODE_IMAGE = 0u;
const uint MODE_SECTOR = 2u;
const uint MODE_ARC = 3u;
const uint MODE_RIGHT_TRIANGLE = 4u;
const uint MODE_QUAD = 5u;

@include_block unpack_color

vec2 snapVertex(vec2 clip) {
    vec2 pixel = (clip + 1.0) * textureVec.zw;
    return floor(pixel + 0.5) / textureVec.zw - 1.0;
}

// GLSL ES 3.00 / WebGL 2 缺少 packUnorm4x8，统一用位移打包 RGBA8。
uint packColor(vec4 value) {
    uvec4 c = uvec4(round(value * 255.0));
    return c.r | (c.g << 8) | (c.b << 16) | (c.a << 24);
}

// 先按原 Alpha 预乘，纯加法只将输出 Alpha 置零。
vec4 textureTint(vec4 tint, float scale, bool additive) {
    return vec4(tint.rgb * (tint.a * scale), additive ? 0.0 : tint.a);
}

void main() {
    uvec2 side = uvec2(gl_VertexIndex & 1, gl_VertexIndex >> 1 & 1);
    uint sampleFilter = vertex_bytes.z & 1u;
    uint snap = (vertex_bytes.z >> 1u) & 3u;
    bool additive = (vertex_bytes.z & 8u) != 0u;
    uint mode = vertex_bytes.w;
    float colorScale = float(vertex_bytes.x) * 0.02;
    if (mode == MODE_QUAD) {
        bool left = side.x == 0u;
        vec2 point;
        vec4 tint;
        if (side.y == 0u) {
            point = left ? vertex_position : vertex_scale;
            tint = left ? vertex_color : vertex_add_color;
        } else {
            point = left ? vertex_pivot : vertex_skew;
            tint = unpackColor(left ? vertex_texture.z : vertex_texture.w);
        }
        color = textureTint(tint, colorScale, additive);
        add_color = vec3(0.0);
        vec2 clip = point * transform.xy + transform.zw;
        if (snap == 1u) clip = snapVertex(clip);
        gl_Position = vec4(clip, 0, 1);

        // 先选取当前角对应的 16.8 定点端点，再还原像素坐标。
        uvec2 shift = side * 16u;
        uvec2 whole = (vertex_texture.xy >> shift) & 65535u;
        uvec2 fraction = (uvec2(vertex_radian) >> (shift + uvec2(0u, 8u))) & 255u;
        vec2 uv = vec2((whole << 8u) | fraction) / 256.0;
        uvw = vec3(uv * textureVec.xy, float(vertex_bytes.y));
        extra = sampleFilter;
        return;
    }
    vec2 corner = vec2(side);
    vec4 params = uintBitsToFloat(vertex_texture);
    float radian = uintBitsToFloat(vertex_radian);
    if (mode != MODE_IMAGE) {
        color = vec4(vertex_color.rgb * vertex_color.a, vertex_color.a);
        // 按最终缩放将一个目标像素换算到形状局部坐标。零缩放的轴保持退化。
        bool radial = mode == MODE_SECTOR || mode == MODE_ARC;
        vec2 halfSize = radial ? params.xx : params.xy;
        vec2 scale = vertex_scale / (2.0 * halfSize);
        vec2 pixels = abs(scale * transform.xy * textureVec.zw);
        vec2 margin = 1.0 / mix(pixels, vec2(1.0), equal(pixels, vec2(0.0)));
        vec2 local = (corner * 2.0 - 1.0) * (halfSize + margin);
        // 先外扩再裁剪，不相交时四边形退化。
        if (vertex_bytes.y != 0u) {
            local = clamp(local, vertex_pivot, vertex_skew);
        }
        vec2 point = vertex_position + local * scale;
        gl_Position = vec4(point * transform.xy + transform.zw, 0, 1);
        uvw = vec3(local, -halfSize.x);
        add_color = params.yzw;
        if (mode == MODE_RIGHT_TRIANGLE) {
            // 裁剪后镜像到直角位于左上角的局部坐标系。
            uint dir = uint(params.z);
            if ((dir & 1u) != 0u) uvw.x = -uvw.x;
            if ((dir & 2u) != 0u) uvw.y = -uvw.y;
            add_color.y = -1.0;
        } else if (radial) {
            add_color.x = -add_color.x;
            if (mode == MODE_ARC) add_color.y = -add_color.y;
            // 在原坐标系裁剪后，将扫角中线对齐局部正 X 轴。
            float c = cos(radian);
            float s = sin(radian);
            uvw.xy = mat2(c, -s, s, c) * local;
        }
        extra = packColor(vertex_add_color);
        return;
    }

    color = textureTint(vertex_color, colorScale, additive);

    // 以固定中心为原点生成四角，再应用绘制尺寸。
    vec2 scaled = (corner - vertex_pivot) * vertex_scale;
    // 合并斜切和旋转，保持两条局部轴的长度。
    float angleX = radian + vertex_skew.y;
    float angleY = radian - vertex_skew.x;
    vec2 axisX = vec2(cos(angleX), sin(angleX));
    vec2 axisY = vec2(-sin(angleY), cos(angleY));
    vec2 rotated = axisX * scaled.x + axisY * scaled.y;
    // 最后平移到固定中心，缩放、斜切和旋转都不会移动这个中心。
    vec2 point = rotated + vertex_position;
    // 默认直接使用投影结果，仅开启对齐时换算像素坐标。
    vec2 clip = point * transform.xy + transform.zw;
    if (snap == 2u) {
        // position：局部左上角经过相同的变换，四个顶点共用它的取整偏移。
        vec2 origin = -vertex_pivot * vertex_scale;
        vec2 refPoint = vertex_position + (axisX * origin.x + axisY * origin.y);
        vec2 refClip = refPoint * transform.xy + transform.zw;
        vec2 pixel = (refClip + 1.0) * textureVec.zw;
        clip += (floor(pixel + 0.5) - pixel) / textureVec.zw;
    } else if (snap == 1u) {
        clip = snapVertex(clip);
    }
    gl_Position = vec4(clip, 0, 1);

    // 加色只增加 RGB，不增加遮挡背景的 Alpha，强度由自己的 Alpha 控制。
    // 不乘 vertex_color.a：它为零时仍能加色，实现只变亮、不遮挡背景的效果。
    add_color = vertex_add_color.rgb * vertex_add_color.a;
    vec2 uv = params.xy + corner * params.zw;
    uvw = vec3(uv * textureVec.xy, float(vertex_bytes.y));
    extra = sampleFilter;
}
@end

@fs fs

layout(binding=0) uniform texture2DArray tex;
layout(binding=0) uniform sampler nearestSmp;
layout(binding=1) uniform sampler linearSmp;

in vec4 color;
flat in vec3 add_color;
in vec3 uvw;
flat in uint extra;
out vec4 frag_color;

@include_block unpack_color

float sdRoundedBox(vec2 p, vec2 halfSize, float radius) {
    vec2 q = abs(p) - halfSize + radius;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - radius;
}

// 斜边经过矩形中心。三个半平面取交，内部距离用于向内描边。
float sdRightTriangle(vec2 p, vec2 halfSize) {
    vec2 sides = -p - halfSize;
    float diagonal = dot(p, normalize(halfSize.yx));
    return max(max(sides.x, sides.y), diagonal);
}

// profile 为扇形内半径，负值表示圆头圆弧的负半线宽。
float sdRadial(vec2 p, float outer, float angle, float profile) {
    float radius = length(p);
    float inner = profile < 0.0 ? outer + 2.0 * profile : profile;
    float ring = radius - outer;
    if (inner > 0.0) ring = max(ring, inner - radius);
    // 整圈没有径向边，避免接缝处出现描边。
    if (angle >= 3.141592653589793) return ring;

    p.y = abs(p.y);
    vec2 axis = vec2(cos(angle), sin(angle));
    bool outside = p.y * axis.x > p.x * axis.y;
    if (profile < 0.0) {
        float center = outer + profile;
        float d = outside ? length(p - center * axis) : abs(radius - center);
        return d + profile;
    }

    // 最近的径向边是有限线段，端点处也要保留正确距离。
    float along = clamp(dot(p, axis), inner, outer);
    float side = length(p - along * axis);
    return outside ? side : max(ring, -side);
}

void main() {
    // 所有形状汇合后再求导，保持一致控制流。
    vec2 halfSize = vec2(-uvw.z, add_color.x);
    float d;
    if (add_color.x < 0.0) {
        d = sdRadial(uvw.xy, halfSize.x, -add_color.x, add_color.y);
    } else if (add_color.y < 0.0) {
        d = sdRightTriangle(uvw.xy, halfSize);
    } else {
        d = sdRoundedBox(uvw.xy, halfSize, add_color.y);
    }
    float aa = max(fwidth(d), 0.0001);
    if (uvw.z < 0.0) {
        float width = add_color.z;
        float outer = clamp(0.5 - d / aa, 0.0, 1.0);
        float inner = clamp(0.5 - (d + width) / aa, 0.0, 1.0);
        vec4 edge = unpackColor(extra);
        edge.rgb *= edge.a;
        // 边框独占内侧边缘，半透明边框不与填充色叠加。
        frag_color = color * inner + edge * (outer - inner);
        return;
    }

    // 默认 quad 只采样视图的第 0 级 mip，无需计算导数。
    vec4 sampled;
    if (extra == 0u) {
        sampled = textureLod(sampler2DArray(tex, nearestSmp), uvw, 0.0);
    } else {
        sampled = textureLod(sampler2DArray(tex, linearSmp), uvw, 0.0);
    }
    frag_color = sampled * color + vec4(add_color * sampled.a, 0.0);
}
@end

@fs msdf_fs

layout(binding=0) uniform texture2DArray tex;
layout(binding=1) uniform sampler linearSmp;

in vec4 color;
flat in vec3 add_color;
in vec3 uvw;
flat in uint extra;
out vec4 frag_color;

float median(float red, float green, float blue) {
    return max(min(red, green), min(max(red, green), blue));
}

void main() {
    vec3 value = texture(sampler2DArray(tex, linearSmp), uvw).rgb;
    float distance = median(value.r, value.g, value.b) - 0.5;
    vec2 unitRange = vec2(2.0) /
        vec2(textureSize(sampler2DArray(tex, linearSmp), 0).xy);
    vec2 screenSize = vec2(1.0) / fwidth(uvw.xy);
    float screenRange = max(0.5 * dot(unitRange, screenSize), 1.0);
    float opacity = clamp(distance * screenRange + 0.5, 0.0, 1.0);
    // 先生成预乘字形覆盖率，再应用乘色和加色。
    frag_color = vec4(opacity) * color + vec4(add_color * opacity, 0.0);
}
@end

@program quad vs fs
@program msdf vs msdf_fs
