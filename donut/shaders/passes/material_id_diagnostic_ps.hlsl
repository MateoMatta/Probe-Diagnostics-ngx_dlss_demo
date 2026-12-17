#include <donut/shaders/scene_material.hlsli>

void main(in float4 position : SV_Position, in SceneVertex vertex,
          out float4 color : SV_Target0, out uint materialId : SV_Target1)
{
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    clip(surface.opacity - 0.5);
    color = float4(surface.diffuseColor, surface.opacity);
    materialId = uint(g_Material.materialID);
}
