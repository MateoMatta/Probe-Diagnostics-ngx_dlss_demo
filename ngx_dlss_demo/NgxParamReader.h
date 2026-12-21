#pragma once

// Tolerant readback of NVSDK_NGX_Parameter keys: each reader tries the Get() overloads in a fixed fallback order and
// reports which type succeeded. Idea inspired by GITC-Uplift (MIT, Copyright (c) 2026 Hussain Abdullah); code is original.
#if USE_DX11
#include <nvsdk_ngx.h>
#include <d3d11.h>

namespace ngx_param_reader
{
    enum class Type { None, UInt, Int, ULongLong, Float, Double, D3D11Resource, VoidPtr };

    inline const char* type_name(Type type)
    {
        switch (type)
        {
        case Type::UInt: return "uint";
        case Type::Int: return "int";
        case Type::ULongLong: return "ull";
        case Type::Float: return "float";
        case Type::Double: return "double";
        case Type::D3D11Resource: return "d3d11res";
        case Type::VoidPtr: return "void";
        default: return "none";
        }
    }

    struct UIntRead { bool found = false; Type type = Type::None; unsigned long long value = 0; };
    struct FloatRead { bool found = false; Type type = Type::None; double value = 0.0; };
    struct ResourceRead { bool found = false; Type type = Type::None; void* value = nullptr; };

    // uint -> int -> unsigned long long. A negative int is reported through its two's-complement value; callers that
    // store signed keys compare with a cast.
    inline UIntRead read_uint(const NVSDK_NGX_Parameter* params, const char* key)
    {
        UIntRead out;
        if (!params || !key)
            return out;
        unsigned int u = 0;
        int i = 0;
        unsigned long long ull = 0;
        if (params->Get(key, &u) == NVSDK_NGX_Result_Success) { out = { true, Type::UInt, u }; return out; }
        if (params->Get(key, &i) == NVSDK_NGX_Result_Success) { out = { true, Type::Int, static_cast<unsigned long long>(static_cast<long long>(i)) }; return out; }
        if (params->Get(key, &ull) == NVSDK_NGX_Result_Success) { out = { true, Type::ULongLong, ull }; return out; }
        return out;
    }

    // float -> double.
    inline FloatRead read_float(const NVSDK_NGX_Parameter* params, const char* key)
    {
        FloatRead out;
        if (!params || !key)
            return out;
        float f = 0.f;
        double d = 0.0;
        if (params->Get(key, &f) == NVSDK_NGX_Result_Success) { out = { true, Type::Float, f }; return out; }
        if (params->Get(key, &d) == NVSDK_NGX_Result_Success) { out = { true, Type::Double, d }; return out; }
        return out;
    }

    // ID3D11Resource* -> void*.
    inline ResourceRead read_resource(const NVSDK_NGX_Parameter* params, const char* key)
    {
        ResourceRead out;
        if (!params || !key)
            return out;
        ID3D11Resource* r = nullptr;
        void* v = nullptr;
        if (params->Get(key, &r) == NVSDK_NGX_Result_Success) { out = { true, Type::D3D11Resource, r }; return out; }
        if (params->Get(key, &v) == NVSDK_NGX_Result_Success) { out = { true, Type::VoidPtr, v }; return out; }
        return out;
    }
}
#endif
