#include <donut/shaders/scene_material.hlsli>

// E1.6: per-pixel draw/primitive identity of the ORIGINAL G-buffer pass, written by a separate pass that reads the original
// depth (depth func EQUAL, depth write off). Replicates gbuffer_ps.hlsl's clip; alpha-to-coverage for alpha-tested materials is
// replicated by the pipeline (SV_Target0.a = opacity, like the original diffuse channel).
cbuffer c_IdentityDraw : register(b2 DESCRIPTOR_SET_1)
{
    uint g_IdentityDrawId;
};

struct IdentityOutput
{
    float4 alphaDriver : SV_Target0;
    uint4 identity : SV_Target1;
};

IdentityOutput main_identity(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID)
{
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    clip(surface.opacity - 0.5);
    IdentityOutput output;
    output.alphaDriver = float4(surface.diffuseColor, surface.opacity);
    // x = materialID, y = SV_PrimitiveID (draw relative), z = draw ordinal (1-based, mapped to the normalized hash on the CPU),
    // w = 1 marks "a fragment passed EQUAL" (the target is cleared to 0).
    output.identity = uint4(uint(g_Material.materialID), primitive, g_IdentityDrawId, 1u);
    return output;
}

// Additive count of the fragments that pass depth EQUAL (and the same clip): R = number of passing fragments.
struct CountOutput
{
    float4 alphaDriver : SV_Target0;
    float4 count : SV_Target1;
};

CountOutput main_count(in float4 position : SV_Position, in SceneVertex vertex, in uint primitive : SV_PrimitiveID)
{
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    clip(surface.opacity - 0.5);
    CountOutput output;
    output.alphaDriver = float4(surface.diffuseColor, surface.opacity);
    output.count = float4(1, 0, 0, 0);
    return output;
}
