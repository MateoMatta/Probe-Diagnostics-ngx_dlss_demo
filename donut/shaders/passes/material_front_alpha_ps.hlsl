#include <donut/shaders/scene_material.hlsli>

Texture2D<float> t_PreviousDepth : register(t4 DESCRIPTOR_SET_1);
cbuffer c_AlphaDraw : register(b2 DESCRIPTOR_SET_1)
{
    uint g_AlphaDrawId;
};

struct AlphaObservation
{
    float4 material : SV_Target0;
    float4 gradients : SV_Target1;
    float4 positionPrimitive : SV_Target2;
    float4 draw : SV_Target3;
};

AlphaObservation Observe(in SceneVertex vertex, in uint primitive)
{
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    AlphaObservation observation;
    observation.material = float4(float(g_Material.materialID), surface.opacity, vertex.m_uv);
    observation.gradients = float4(ddx(vertex.m_uv), ddy(vertex.m_uv));
    observation.positionPrimitive = float4(vertex.m_pos, float(primitive));
    observation.draw = float4(float(g_AlphaDrawId), 0, 0, 0);
    return observation;
}

AlphaObservation main(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID)
{
    return Observe(vertex, primitive);
}

AlphaObservation main_peel(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID)
{
    AlphaObservation observation = Observe(vertex, primitive);
    uint currentDepth = uint(round(saturate(position.z) * 16777215.0));
    uint previousDepth = uint(round(t_PreviousDepth.Load(int3(position.xy, 0)) * 16777215.0));
    if (currentDepth <= previousDepth)
        discard;
    return observation;
}
