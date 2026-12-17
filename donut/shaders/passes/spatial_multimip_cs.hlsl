Texture2D<float4> image : register(t0);
StructuredBuffer<float2> coordinates : register(t1);
SamplerState anisotropicSampler : register(s0);

struct Samples
{
    float4 horizontal;
    float4 vertical;
    float4 diagonal;
};
RWStructuredBuffer<Samples> results : register(u0);

[numthreads(1, 1, 1)]
void main(uint3 id : SV_DispatchThreadID)
{
    float2 uv = coordinates[id.x];
    float texel = 1.4142135623730951 / 2048.0;
    float diagonal = 0.7071067811865475 * texel;
    results[id.x].horizontal = image.SampleGrad(anisotropicSampler, uv, float2(8 * texel, 0), float2(0, texel));
    results[id.x].vertical = image.SampleGrad(anisotropicSampler, uv, float2(0, 8 * texel), float2(texel, 0));
    results[id.x].diagonal = image.SampleGrad(anisotropicSampler, uv, float2(8 * diagonal, 8 * diagonal), float2(-diagonal, diagonal));
}
