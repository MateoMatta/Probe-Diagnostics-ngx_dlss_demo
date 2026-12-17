#pragma once

#if USE_DX11
#include <cstddef>
#include <cstdint>
struct ID3D11Device;
struct GBufferFillConstants;

struct IdentityTestResult
{
    unsigned cases = 0;
    uint64_t pixels = 0;
    uint64_t mismatches = 0;
    long error = 0;
};

IdentityTestResult run_identity_selftest(ID3D11Device* sourceDevice);
long run_srgb_selftest(ID3D11Device* sourceDevice, uint8_t values[2][4]);

struct GBufferReferenceResult
{
    unsigned cases = 0;
    unsigned mismatches = 0;
    unsigned caseMismatches[7] {};
    unsigned localRejected = 0, viewRejected = 0;
    unsigned normalMapRejected = 0, roughnessRejected = 0;
    bool nonUniformTested = false, nonUniformCorrect = false, nonUniformNaive = false;
    float nonUniformNormal[3] {}, nonUniformDot = 0.f;
    bool nonUniformMapped = false, nonUniformMirrored = false, nonUniformSheared = false;
    long error = 0;
};

GBufferReferenceResult run_gbuffer_reference_test(ID3D11Device* sourceDevice,
    const void* vertexBlob, size_t vertexSize, const void* pixelBlob, size_t pixelSize, bool texturedMaterials);

struct ToksvigTestResult
{
    unsigned cases = 0, mismatches = 0, nonfinite = 0, zeroPowerNonfinite = 0;
    unsigned firstMismatch = 0;
    float maxError = 0.f;
    float firstExpected = 0.f, firstActual = 0.f;
    long error = 0;
};

ToksvigTestResult run_toksvig_test(ID3D11Device* sourceDevice, const void* blob, size_t blobSize);

struct JitterRasterResult
{
    unsigned mismatches = 0, crossAxisMismatches = 0, signRejected = 0, doubleScaleRejected = 0;
    unsigned coverage[4] {};
    long error = 0;
};

JitterRasterResult run_jitter_raster_test(ID3D11Device* sourceDevice, const float* inverseBase,
    const float* base, const float* jittered, unsigned width, unsigned height, float jitterX, float jitterY,
    const void* vertexBlob = nullptr, size_t vertexSize = 0, const GBufferFillConstants* captured = nullptr);
#endif
