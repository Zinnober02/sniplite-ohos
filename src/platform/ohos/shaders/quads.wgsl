// 合成器图层着色器：每个图层是一个四边形，顶点自带 NDC 位置、纹理坐标和不透明度。
// 纹理与输出颜色都是预乘 BGRA，混合用 ONE 加 ONE_MINUS_SRC_ALPHA。

struct VertexOut {
  @builtin(position) position: vec4<f32>,
  @location(0) uv: vec2<f32>,
  @location(1) opacity: f32,
};

@vertex
fn vs_main(
  @location(0) position: vec2<f32>,
  @location(1) uv: vec2<f32>,
  @location(2) opacity: f32,
) -> VertexOut {
  var out: VertexOut;
  out.position = vec4<f32>(position, 0.0, 1.0);
  out.uv = uv;
  out.opacity = opacity;
  return out;
}

@group(0) @binding(0) var tex: texture_2d<f32>;
@group(0) @binding(1) var samp: sampler;

@fragment
fn fs_main(in: VertexOut) -> @location(0) vec4<f32> {
  return textureSample(tex, samp, in.uv) * in.opacity;
}
