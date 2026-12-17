Texture2D<float4> image : register(t0);
StructuredBuffer<float2> coordinates : register(t1);
SamplerState linearSampler : register(s0);
SamplerState anisotropicSampler : register(s1);

struct Samples
{
    float linearValue;
    float x4;
    float x8;
    float y8;
    float diagonalPositive;
    float diagonalNegative;
};
RWStructuredBuffer<Samples> results : register(u0);

[numthreads(1, 1, 1)]
void main(uint3 id : SV_DispatchThreadID)
{
    float2 uv = coordinates[id.x];
    float texel = 1.0 / 1024.0;
    float diagonal = 0.7071067811865475 * texel;
    results[id.x].linearValue = image.SampleGrad(linearSampler, uv, float2(8 * texel, 0), float2(0, texel)).r;
    results[id.x].x4 = image.SampleGrad(anisotropicSampler, uv, float2(4 * texel, 0), float2(0, texel)).r;
    results[id.x].x8 = image.SampleGrad(anisotropicSampler, uv, float2(8 * texel, 0), float2(0, texel)).r;
    results[id.x].y8 = image.SampleGrad(anisotropicSampler, uv, float2(0, 8 * texel), float2(texel, 0)).r;
    results[id.x].diagonalPositive = image.SampleGrad(anisotropicSampler, uv, float2(8 * diagonal, 8 * diagonal), float2(-diagonal, diagonal)).r;
    results[id.x].diagonalNegative = image.SampleGrad(anisotropicSampler, uv, float2(8 * diagonal, -8 * diagonal), float2(diagonal, diagonal)).r;
}
