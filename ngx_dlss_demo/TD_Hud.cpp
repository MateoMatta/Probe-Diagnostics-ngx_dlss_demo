// TD_Hud.cpp - E1.12 mechanical extraction from TemporalDiagnostics.cpp (synthetic HUD, HUD-less copy, opacity mask and readback verification).
// Code moved as-is; shared helpers come from TD_Internal.h.
#include "TD_Internal.h"

#if USE_DX11

namespace temporal_diagnostics
{
namespace
{
    // Synthetic HUD geometry in normalized target coordinates (origin top-left). The two rectangles are disjoint.
    const donut::math::box2 kHudOpaqueBox(donut::math::float2(0.05f, 0.86f), donut::math::float2(0.35f, 0.94f));
    const donut::math::box2 kHudTranslucentBox(donut::math::float2(0.40f, 0.78f), donut::math::float2(0.70f, 0.94f));
    constexpr uint8_t kHudOpaqueColor[4] = { 200, 40, 40, 255 };
    constexpr uint8_t kHudTranslucentColor[4] = { 40, 120, 220, 128 };

    // E1.9 (decision D6): the HUD-less copy and the opacity mask are tagged with ID3D11Resource::SetPrivateData so the add-on can
    // find them among the resources it tracks. Fixed project GUID (the add-on declares the identical value in AddonHudResources.h):
    //   {6F0D4C1A-7B2E-4A53-9C8D-1E5F2A3B4C6D}; payload = HudTagPayload (8 bytes: version=1, role 1 = hudless, 2 = mask).
    // OPTISCALER_DEMO_HUD_NO_TAG=1 skips the tag (negative control of the V3 case hud-observe); nothing else changes.
    const GUID kHudTagGuid = { 0x6F0D4C1A, 0x7B2E, 0x4A53, { 0x9C, 0x8D, 0x1E, 0x5F, 0x2A, 0x3B, 0x4C, 0x6D } };
    struct HudTagPayload
    {
        uint32_t version;
        uint32_t role;
    };
    constexpr uint32_t kHudRoleHudless = 1, kHudRoleMask = 2;

    // "1" = never tag; "2" = tag the first pair only, so the textures recreated by a resize stay untagged (C6 negative control).
    bool hud_tag_disabled(bool recreated)
    {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_HUD_NO_TAG", value, 8);
        return size == 1 && (value[0] == L'1' || (value[0] == L'2' && recreated));
    }

    // Frames with a readback sample: 30..120 by default; 30..300 (same step) only with OPTISCALER_DEMO_HUD_EXTRA_FRAMES=1, so that
    // the HUD hand-off is also checked after the resizes of -diagnostic-resize (requested at frames 120 and 240).
    uint64_t hud_last_sampled_frame()
    {
        wchar_t value[8] {};
        const DWORD size = GetEnvironmentVariableW(L"OPTISCALER_DEMO_HUD_EXTRA_FRAMES", value, 8);
        return size == 1 && value[0] == L'1' ? 300 : 120;
    }

    HRESULT tag_hud_resource(ID3D11Resource* resource, uint32_t role)
    {
        if (!resource)
            return E_POINTER;
        const HudTagPayload payload { 1, role };
        return resource->SetPrivateData(kHudTagGuid, sizeof(payload), &payload);
    }

    struct HudState
    {
        nvrhi::TextureHandle hudless, mask, opaqueColor, translucentColor, maskHalf;
        nvrhi::FramebufferHandle maskFramebuffer;
        nvrhi::BindingSetHandle opaqueSet, translucentSet, whiteSet, halfSet;
        std::unordered_map<nvrhi::FramebufferInfo, nvrhi::GraphicsPipelineHandle> opaquePso, blendPso;
        unsigned width = 0, height = 0;
    };
    HudState hudState;

    // The backbuffer may be an sRGB format; constant textures use the same format so the stored bytes equal the HUD color.
    nvrhi::TextureHandle make_hud_constant_texture(nvrhi::IDevice* device, nvrhi::ICommandList* commandList,
                                                   nvrhi::Format format, const uint8_t (&rgba)[4], const char* name)
    {
        nvrhi::TextureDesc desc;
        desc.width = 1; desc.height = 1;
        desc.format = format;
        desc.debugName = name;
        desc.initialState = nvrhi::ResourceStates::SHADER_RESOURCE;
        desc.keepInitialState = true;
        nvrhi::TextureHandle texture = device->createTexture(desc);
        commandList->writeTexture(texture, 0, 0, rgba, 4);
        return texture;
    }

    void draw_hud_rect(nvrhi::ICommandList* commandList, donut::engine::CommonRenderPasses* passes,
                       nvrhi::IFramebuffer* target, const nvrhi::Viewport& viewport, nvrhi::IGraphicsPipeline* pso,
                       nvrhi::IBindingSet* source, const donut::math::box2& box)
    {
        nvrhi::GraphicsState state;
        state.pipeline = pso;
        state.framebuffer = target;
        state.bindings = { source };
        state.viewport.addViewport(viewport);
        state.viewport.addScissorRect(nvrhi::Rect(viewport));
        BlitConstants constants = {};
        constants.sourceOrigin = donut::math::float2(0.f, 0.f);
        constants.sourceSize = donut::math::float2(1.f, 1.f);
        constants.targetOrigin = donut::math::float2(box.m_mins);
        constants.targetSize = box.diagonal();
        commandList->writeBuffer(passes->m_BlitCB, &constants, sizeof(constants));
        commandList->setGraphicsState(state);
        nvrhi::DrawArguments args;
        args.instanceCount = 1;
        args.vertexCount = 4;
        commandList->draw(args);
    }

    nvrhi::IGraphicsPipeline* hud_pipeline(nvrhi::IDevice* device, donut::engine::CommonRenderPasses* passes,
                                           std::unordered_map<nvrhi::FramebufferInfo, nvrhi::GraphicsPipelineHandle>& cache,
                                           nvrhi::IFramebuffer* target, bool blend)
    {
        nvrhi::GraphicsPipelineHandle& pso = cache[target->GetFramebufferInfo()];
        if (!pso)
        {
            nvrhi::GraphicsPipelineDesc desc;
            desc.bindingLayouts = { passes->m_BlitBindingLayout };
            desc.VS = passes->m_RectVS;
            desc.PS = passes->m_BlitPS;
            desc.primType = nvrhi::PrimitiveType::TRIANGLE_STRIP;
            desc.renderState.rasterState.cullMode = nvrhi::RasterState::CULL_NONE;
            desc.renderState.depthStencilState.depthEnable = false;
            desc.renderState.depthStencilState.stencilEnable = false;
            if (blend)
            {
                auto& blendState = desc.renderState.blendState;
                blendState.blendEnable[0] = true;
                blendState.srcBlend[0] = nvrhi::BlendState::BLEND_SRC_ALPHA;
                blendState.destBlend[0] = nvrhi::BlendState::BLEND_INV_SRC_ALPHA;
                blendState.blendOp[0] = nvrhi::BlendState::BLEND_OP_ADD;
                blendState.srcBlendAlpha[0] = nvrhi::BlendState::BLEND_ZERO;
                blendState.destBlendAlpha[0] = nvrhi::BlendState::BLEND_ONE;
                blendState.blendOpAlpha[0] = nvrhi::BlendState::BLEND_OP_ADD;
            }
            pso = device->createGraphicsPipeline(desc, target);
        }
        return pso;
    }

    bool hud_diff_exceeds(const uint8_t* a, const uint8_t* b, int tolerance)
    {
        for (int c = 0; c < 3; ++c)
            if (std::abs(static_cast<int>(a[c]) - static_cast<int>(b[c])) > tolerance)
                return true;
        return false;
    }

    float hud_srgb_decode(float v)
    {
        return v <= 0.04045f ? v / 12.92f : std::pow((v + 0.055f) / 1.055f, 2.4f);
    }

    float hud_srgb_encode(float v)
    {
        return v <= 0.0031308f ? v * 12.92f : 1.055f * std::pow(v, 1.f / 2.4f) - 0.055f;
    }

    // Raw byte readback of an RGBA8 UNORM / UNORM_SRGB / TYPELESS texture (read_ldr only accepts plain UNORM).
    // Whether the render target view is sRGB is taken from the nvrhi format by the caller, not from the native resource.
    bool read_hud_rgba8(ID3D11DeviceContext* context, ID3D11Resource* resource, std::vector<uint8_t>& pixels,
                        unsigned& width, unsigned& height)
    {
        ComPtr<ID3D11Texture2D> texture;
        if (!context || !resource || FAILED(resource->QueryInterface(IID_PPV_ARGS(&texture))))
            return false;
        D3D11_TEXTURE2D_DESC desc {};
        texture->GetDesc(&desc);
        if (desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM_SRGB && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM &&
            desc.Format != DXGI_FORMAT_R8G8B8A8_TYPELESS)
            return false;
        if (desc.MipLevels != 1 || desc.ArraySize != 1 ||
            desc.SampleDesc.Count != 1)
            return false;
        width = desc.Width; height = desc.Height;
        ComPtr<ID3D11Device> device;
        context->GetDevice(&device);
        desc.Usage = D3D11_USAGE_STAGING; desc.BindFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ; desc.MiscFlags = 0;
        ComPtr<ID3D11Texture2D> staging;
        if (FAILED(device->CreateTexture2D(&desc, nullptr, &staging)))
            return false;
        context->CopyResource(staging.Get(), texture.Get());
        D3D11_MAPPED_SUBRESOURCE mapped {};
        if (FAILED(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
            return false;
        pixels.resize(static_cast<size_t>(width) * height * 4);
        for (unsigned y = 0; y < height; ++y)
            memcpy(pixels.data() + static_cast<size_t>(y) * width * 4,
                   static_cast<const uint8_t*>(mapped.pData) + static_cast<size_t>(y) * mapped.RowPitch,
                   static_cast<size_t>(width) * 4);
        context->Unmap(staging.Get(), 0);
        return true;
    }

    void verify_diagnostic_hud(nvrhi::IDevice* device, nvrhi::ITexture* backBuffer)
    {
        auto& log = logger();
        ID3D11DeviceContext* context = device->getNativeObject(nvrhi::ObjectTypes::D3D11_DeviceContext);
        std::vector<uint8_t> finalPixels, hudlessPixels, maskPixels;
        unsigned width = 0, height = 0, hudlessWidth = 0, hudlessHeight = 0, maskWidth = 0, maskHeight = 0;
        const bool finalSrgb = backBuffer->GetDesc().format == nvrhi::Format::SRGBA8_UNORM;
        if (!read_hud_rgba8(context, native(backBuffer), finalPixels, width, height) ||
            !read_hud_rgba8(context, native(hudState.hudless), hudlessPixels, hudlessWidth, hudlessHeight) ||
            !read_hud_rgba8(context, native(hudState.mask), maskPixels, maskWidth, maskHeight) ||
            hudlessWidth != width || hudlessHeight != height || maskWidth != width || maskHeight != height)
        {
            log.write("event=hud_resources status=error stage=readback");
            return;
        }
        // Blend rounding allowance for the 50%-alpha rectangle (8-bit UNORM, alpha 128/255).
        constexpr int kOpaqueTolerance = 1, kTranslucentTolerance = 2;
        uint64_t opaquePixels = 0, translucentPixels = 0, outsideMismatch = 0, opaqueMismatch = 0,
                 translucentMismatch = 0, changedInHud = 0, maskInvalid = 0;
        const float alpha = static_cast<float>(kHudTranslucentColor[3]) / 255.f;
        for (size_t i = 0; i < finalPixels.size(); i += 4)
        {
            const uint8_t* f = &finalPixels[i];
            const uint8_t* h = &hudlessPixels[i];
            const uint8_t m = maskPixels[i];
            if (m == 0)
            {
                if (hud_diff_exceeds(f, h, 0))
                    ++outsideMismatch;
            }
            else if (m >= 250)
            {
                ++opaquePixels;
                if (hud_diff_exceeds(f, kHudOpaqueColor, kOpaqueTolerance))
                    ++opaqueMismatch;
                if (hud_diff_exceeds(f, h, 0))
                    ++changedInHud;
            }
            else if (m >= 120 && m <= 136)
            {
                ++translucentPixels;
                uint8_t expected[3];
                for (int c = 0; c < 3; ++c)
                {
                    // Blending happens in linear space when the render target view is sRGB.
                    float background = h[c] / 255.f, color = kHudTranslucentColor[c] / 255.f;
                    if (finalSrgb) { background = hud_srgb_decode(background); color = hud_srgb_decode(color); }
                    float blended = background + (color - background) * alpha;
                    if (finalSrgb) blended = hud_srgb_encode(blended);
                    expected[c] = static_cast<uint8_t>((std::min)(255.f, (std::max)(0.f, blended * 255.f + 0.5f)));
                }
                if (hud_diff_exceeds(f, expected, kTranslucentTolerance))
                    ++translucentMismatch;
                if (hud_diff_exceeds(f, h, 0))
                    ++changedInHud;
            }
            else
                ++maskInvalid;
        }
        const uint64_t hudPixels = opaquePixels + translucentPixels;
        const bool pass = hudPixels > 0 && opaquePixels > 0 && translucentPixels > 0 && outsideMismatch == 0 &&
                          opaqueMismatch == 0 && translucentMismatch == 0 && maskInvalid == 0 && changedInHud > 0;
        D3D11_TEXTURE2D_DESC hudlessDesc {}, maskDesc {};
        ComPtr<ID3D11Texture2D> hudlessTexture, maskTexture;
        native(hudState.hudless)->QueryInterface(IID_PPV_ARGS(&hudlessTexture));
        native(hudState.mask)->QueryInterface(IID_PPV_ARGS(&maskTexture));
        if (hudlessTexture) hudlessTexture->GetDesc(&hudlessDesc);
        if (maskTexture) maskTexture->GetDesc(&maskDesc);
        log.write("event=hud_resources frame=%llu hudless=%p hudless_format=%u mask=%p mask_format=%u size=%ux%u "
                  "hud_pixels=%llu opaque_pixels=%llu translucent_pixels=%llu outside_mismatch=%llu opaque_mismatch=%llu "
                  "translucent_mismatch=%llu translucent_tolerance=%d mask_invalid=%llu changed_in_hud=%llu status=%s",
                  static_cast<unsigned long long>(log.frame), static_cast<void*>(native(hudState.hudless)),
                  static_cast<unsigned>(hudlessDesc.Format), static_cast<void*>(native(hudState.mask)),
                  static_cast<unsigned>(maskDesc.Format), width, height,
                  static_cast<unsigned long long>(hudPixels), static_cast<unsigned long long>(opaquePixels),
                  static_cast<unsigned long long>(translucentPixels), static_cast<unsigned long long>(outsideMismatch),
                  static_cast<unsigned long long>(opaqueMismatch), static_cast<unsigned long long>(translucentMismatch),
                  kTranslucentTolerance, static_cast<unsigned long long>(maskInvalid),
                  static_cast<unsigned long long>(changedInHud), pass ? "pass" : "error");
    }
}

void draw_diagnostic_hud(nvrhi::IDevice* device, nvrhi::ICommandList* commandList,
                         donut::engine::CommonRenderPasses* passes, nvrhi::IFramebuffer* framebuffer,
                         const nvrhi::Viewport& viewport)
{
    auto& log = logger();
    nvrhi::ITexture* backBuffer = framebuffer->GetDesc().colorAttachments[0].texture;
    const nvrhi::TextureDesc& backDesc = backBuffer->GetDesc();
    auto& hud = hudState;
    if (!hud.opaqueColor)
    {
        hud.opaqueColor = make_hud_constant_texture(device, commandList, backDesc.format, kHudOpaqueColor, "HudOpaqueColor");
        hud.translucentColor = make_hud_constant_texture(device, commandList, backDesc.format, kHudTranslucentColor, "HudTranslucentColor");
        hud.opaqueSet = passes->CreateBlitBindingSet(hud.opaqueColor, 0, 0);
        hud.translucentSet = passes->CreateBlitBindingSet(hud.translucentColor, 0, 0);
        hud.whiteSet = passes->CreateBlitBindingSet(passes->m_WhiteTexture, 0, 0);
        hud.halfSet = passes->CreateBlitBindingSet(passes->m_GrayTexture, 0, 0);
    }
    if (!hud.hudless || hud.width != backDesc.width || hud.height != backDesc.height)
    {
        const bool recreated = static_cast<bool>(hud.hudless);
        nvrhi::TextureDesc desc = backDesc;
        desc.isRenderTarget = false;
        desc.isUAV = false;
        desc.debugName = "HudlessColor";
        desc.initialState = nvrhi::ResourceStates::SHADER_RESOURCE;
        desc.keepInitialState = true;
        hud.hudless = device->createTexture(desc);
        desc.isRenderTarget = true;
        desc.format = nvrhi::Format::RGBA8_UNORM;
        desc.debugName = "HudOpacityMask";
        desc.initialState = nvrhi::ResourceStates::RENDER_TARGET;
        hud.mask = device->createTexture(desc);
        hud.maskFramebuffer = device->createFramebuffer(nvrhi::FramebufferDesc().addColorAttachment(hud.mask));
        hud.width = backDesc.width;
        hud.height = backDesc.height;
        const bool skipTag = hud_tag_disabled(recreated);
        HRESULT tagHudless = E_FAIL, tagMask = E_FAIL;
        if (!skipTag)
        {
            tagHudless = tag_hud_resource(native(hud.hudless), kHudRoleHudless);
            tagMask = tag_hud_resource(native(hud.mask), kHudRoleMask);
        }
        log.write("event=hud_tag hudless=%p mask=%p guid=6F0D4C1A-7B2E-4A53-9C8D-1E5F2A3B4C6D size=%ux%u status=%s",
                  static_cast<void*>(native(hud.hudless)), static_cast<void*>(native(hud.mask)), hud.width, hud.height,
                  skipTag ? "skipped" : (SUCCEEDED(tagHudless) && SUCCEEDED(tagMask) ? "tagged" : "error"));
    }
    // 1. HUD-less copy: the backbuffer exactly as the final scene blit left it.
    commandList->copyTexture(hud.hudless, nvrhi::TextureSlice(), backBuffer, nvrhi::TextureSlice());
    // 2. HUD opacity mask: 0 outside the HUD, 1.0 in the opaque element, 0.5 in the translucent element.
    commandList->clearTextureFloat(hud.mask, nvrhi::AllSubresources, nvrhi::Color(0.f));
    nvrhi::IGraphicsPipeline* maskPso = hud_pipeline(device, passes, hudState.opaquePso, hud.maskFramebuffer, false);
    draw_hud_rect(commandList, passes, hud.maskFramebuffer, viewport, maskPso, hud.whiteSet, kHudOpaqueBox);
    draw_hud_rect(commandList, passes, hud.maskFramebuffer, viewport, maskPso, hud.halfSet, kHudTranslucentBox);
    // 3. HUD into the backbuffer: opaque rectangle, then 50%-alpha rectangle.
    draw_hud_rect(commandList, passes, framebuffer, viewport,
                  hud_pipeline(device, passes, hudState.opaquePso, framebuffer, false), hud.opaqueSet, kHudOpaqueBox);
    draw_hud_rect(commandList, passes, framebuffer, viewport,
                  hud_pipeline(device, passes, hudState.blendPso, framebuffer, true), hud.translucentSet, kHudTranslucentBox);
    // E1.14f1, OPTISCALER_DEMO_SR_TEST hud=lines: one pixel lines and small digits, opaque (white) and 50 % (blue).
    static const bool lines = [] { wchar_t value[256] = {}; const DWORD size = GetEnvironmentVariableW(
        L"OPTISCALER_DEMO_SR_TEST", value, 256); return size != 0 && size < 256 && wcsstr(value, L"hud=lines") != nullptr; }();
    if (lines)
    {
        // Sizes as fractions (one pixel of a 1280x720 picture), so the layout is the same at every resolution.
        const float px = 1.f / 1280.f, py = 1.f / 720.f;
        const auto draw = [&](float x, float y, float w, float h, bool translucent)
        {
            draw_hud_rect(commandList, passes, framebuffer, viewport,
                          hud_pipeline(device, passes, translucent ? hudState.blendPso : hudState.opaquePso, framebuffer, translucent),
                          translucent ? hud.translucentSet : hud.whiteSet,
                          donut::math::box2(donut::math::float2(x, y), donut::math::float2(x + w, y + h)));
        };
        static const uint16_t digits[] = { 0x7B6F, 0x2C97, 0x73E7, 0x73CF, 0x5BC9, 0x79CF, 0x79EF, 0x7249, 0x7BEF, 0x7BCF };
        for (int side = 0; side < 2; ++side)
        {
            const float left = side == 0 ? 0.05f : 0.40f;
            for (int i = 0; i < 24; ++i)
                draw(left + i * 6 * px, 0.70f, px, 0.05f, side == 1);
            for (int i = 0; i < 3; ++i)
                draw(left, 0.756f + i * 4 * py, 0.25f, py, side == 1);
            for (int d = 0; d < 10; ++d)
                for (int bit = 0; bit < 15; ++bit)
                    if (digits[d] & (0x4000 >> bit))
                        draw(left + (d * 8 + (bit % 3) * 2) * px, 0.64f + (bit / 3) * 2 * py, 2 * px, 2 * py, side == 1);
        }
        // Text and icons inside both rectangles, as a game's HUD has them: medium (4 px cells) and small (2 px cells)
        // letters, two 7x7 icons and thin lines, all white.
        const auto text = [&](float x, float y, int cell, const char* characters)
        {
            for (int n = 0; characters[n] != 0; ++n)
            {
                const char c = characters[n];
                const uint16_t glyph = c >= '0' && c <= '9' ? digits[c - '0'] : c == 'H' ? 0x5BED : c == 'P' ? 0x7BE4
                                       : c == 'A' ? 0x2BED : c == 'M' ? 0x5FED : c == 'O' ? 0x7B6F : 0;
                for (int bit = 0; bit < 15; ++bit)
                    if (glyph & (0x4000 >> bit))
                        draw(x + (n * 4 + bit % 3) * cell * px, y + (bit / 3) * cell * py, cell * px, cell * py, false);
            }
        };
        const auto icon = [&](float x, float y, const uint8_t (&rows)[7])
        {
            for (int row = 0; row < 7; ++row)
                for (int column = 0; column < 7; ++column)
                    if (rows[row] & (0x40 >> column))
                        draw(x + column * 4 * px, y + row * 4 * py, 4 * px, 4 * py, false);
        };
        static const uint8_t heart[7] = { 0x36, 0x7F, 0x7F, 0x7F, 0x3E, 0x1C, 0x08 };
        static const uint8_t shield[7] = { 0x7F, 0x41, 0x5D, 0x5D, 0x22, 0x14, 0x08 };
        text(0.06f, 0.872f, 4, "HP 100");
        text(0.17f, 0.892f, 2, "AMMO 24");
        icon(0.31f, 0.880f, heart);
        draw(0.06f, 0.930f, 0.27f, py, false);
        text(0.42f, 0.800f, 4, "AMMO 24");
        text(0.42f, 0.860f, 2, "HP 100");
        icon(0.66f, 0.800f, shield);
        for (int i = 0; i < 12; ++i)
            draw(0.42f + i * 5 * px, 0.890f, px, 0.035f, false);
        draw(0.42f, 0.932f, 0.26f, py, false);
    }
    static const uint64_t lastSampledFrame = hud_last_sampled_frame();
    if (log.frame >= 30 && log.frame <= lastSampledFrame && log.frame % 30 == 0)
        verify_diagnostic_hud(device, backBuffer);
}

// The file-global hudState would otherwise keep its device children alive until process exit, after the device is released.
void release_diagnostic_hud()
{
    hudState = HudState {};
}
}
#endif
