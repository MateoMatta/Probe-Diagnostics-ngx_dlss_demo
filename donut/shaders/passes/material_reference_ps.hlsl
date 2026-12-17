#pragma pack_matrix(row_major)

#include <donut/shaders/scene_material.hlsli>

void main(
    in float4 position : SV_Position,
    in SceneVertex vertex,
    out float4 diffuse : SV_Target0,
    out float4 specular : SV_Target1,
    out float4 normals : SV_Target2,
    out float4 emissive : SV_Target3,
    out float4 geometryNormal : SV_Target4,
    out float4 tangent : SV_Target5,
    out float4 bitangent : SV_Target6,
    out float4 normalSampling : SV_Target7)
{
    float4 diffuseSample = g_Material.useDiffuseTexture ? t_Diffuse.Sample(s_MaterialSampler, vertex.m_uv) : 1.0;
    specular = g_Material.specularTextureType != SpecularType_None ? t_Specular.Sample(s_MaterialSampler, vertex.m_uv) : 1.0;
    normals = g_Material.useNormalsTexture ? t_Normals.Sample(s_MaterialSampler, vertex.m_uv) : 0.0;
    normalSampling = 0.0;
    if (g_Material.useNormalsTexture)
    {
        float2 uvDx = ddx(vertex.m_uv);
        float2 uvDy = ddy(vertex.m_uv);
        float4 gradientSample = t_Normals.SampleGrad(s_MaterialSampler, vertex.m_uv, uvDx, uvDy);
        float4 wrongGradientSample = t_Normals.SampleGrad(s_MaterialSampler, vertex.m_uv, uvDx * 4.0, uvDy * 4.0);
        float4 difference = abs(normals - gradientSample);
        float4 wrongDifference = abs(normals - wrongGradientSample);
        normalSampling = float4(max(max(difference.x, difference.y), max(difference.z, difference.w)),
                                max(max(wrongDifference.x, wrongDifference.y), max(wrongDifference.z, wrongDifference.w)),
                                t_Normals.CalculateLevelOfDetail(s_MaterialSampler, vertex.m_uv),
                                t_Normals.CalculateLevelOfDetailUnclamped(s_MaterialSampler, vertex.m_uv));
    }
    emissive = g_Material.useEmissiveTexture ? t_Emissive.Sample(s_MaterialSampler, vertex.m_uv) : 1.0;
    SurfaceParams surface = EvaluateSceneMaterial(vertex);
    clip(surface.opacity - 0.5);
    diffuse = float4(surface.diffuseColor, surface.opacity);
    normals.w = diffuseSample.a;
    emissive.w = diffuseSample.r;
    geometryNormal = float4(vertex.m_normal, g_Material.materialID);
    tangent = float4(vertex.m_tangent, diffuseSample.g);
    bitangent = float4(vertex.m_bitangent, diffuseSample.b);
}
