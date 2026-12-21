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

Texture2D<float4> t_PreviousMaterial : register(t5 DESCRIPTOR_SET_1);
Texture2D<float4> t_PreviousPositionPrimitive : register(t6 DESCRIPTOR_SET_1);
Texture2D<float4> t_PreviousDraw : register(t7 DESCRIPTOR_SET_1);

// Diagnostic only: keeps fragments at exactly the previous layer's D24 depth (the ones main_peel discards).
// Additive blend: R = same draw/primitive/material as the previous layer's captured fragment, G = a different one,
// B = sum of the draw ids of the different ones.
float4 main_tie(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID) : SV_Target0
{
    uint currentDepth = uint(round(saturate(position.z) * 16777215.0));
    uint previousDepth = uint(round(t_PreviousDepth.Load(int3(position.xy, 0)) * 16777215.0));
    if (currentDepth != previousDepth)
        discard;
    float4 previousMaterial = t_PreviousMaterial.Load(int3(position.xy, 0));
    float4 previousPosition = t_PreviousPositionPrimitive.Load(int3(position.xy, 0));
    float4 previousDraw = t_PreviousDraw.Load(int3(position.xy, 0));
    bool same = previousMaterial.x == float(g_Material.materialID) &&
                previousPosition.w == float(primitive) && previousDraw.x == float(g_AlphaDrawId);
    return same ? float4(1, 0, 0, 0) : float4(0, 1, float(g_AlphaDrawId), 0);
}

// Diagnostic only: counts fragments strictly deeper than the previous (8th) layer.
// Additive blend: R = deeper fragments, G = deeper fragments with opacity >= 0.5.
float4 main_deeper(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID) : SV_Target0
{
    uint currentDepth = uint(round(saturate(position.z) * 16777215.0));
    uint previousDepth = uint(round(t_PreviousDepth.Load(int3(position.xy, 0)) * 16777215.0));
    if (currentDepth <= previousDepth)
        discard;
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    return float4(1, surface.opacity >= 0.5 ? 1 : 0, 0, 0);
}

// E1.5: opaque-ceiling variant of main_deeper. t_OpaqueDepth is the D24 depth of the opaque (non-alpha-tested) geometry
// (cleared to 1.0 where nothing opaque was drawn, and entirely 1.0 in the control run with the ceiling disabled).
// A fragment deeper than the 8th layer is counted only if it is NOT strictly behind the opaque surface:
// currentDepth > opaqueDepth is occluded; an exact tie with the opaque depth is counted as visible (conservative).
// Additive blend: R = visible deeper fragments, G = visible deeper fragments with opacity >= 0.5.
Texture2D<float> t_OpaqueDepth : register(t8 DESCRIPTOR_SET_1);

float4 main_deeper_visible(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID) : SV_Target0
{
    uint currentDepth = uint(round(saturate(position.z) * 16777215.0));
    uint previousDepth = uint(round(t_PreviousDepth.Load(int3(position.xy, 0)) * 16777215.0));
    if (currentDepth <= previousDepth)
        discard;
    uint opaqueDepth = uint(round(t_OpaqueDepth.Load(int3(position.xy, 0)) * 16777215.0));
    if (currentDepth > opaqueDepth)
        discard;
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    return float4(1, surface.opacity >= 0.5 ? 1 : 0, 0, 0);
}
