#include <donut/shaders/scene_material.hlsli>

StructuredBuffer<float2> inputs : register(t10);
RWStructuredBuffer<float2> results : register(u0);

[numthreads(1, 1, 1)]
void main(uint3 id : SV_DispatchThreadID)
{
    float2 value = inputs[id.x];
    results[id.x] = float2(AdjustRoughnessToksvig(value.x, value.y), RoughnessToSpecPower(value.x));
}
