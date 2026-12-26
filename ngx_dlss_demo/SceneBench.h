// SceneBench.h - E1.14f scene bench: a deterministic test scene with known truth (motion vectors, regions), off unless
// OPTISCALER_DEMO_SCENE_BENCH is set. DX11 only. Every animation is a function of the scene frame number.
#pragma once

#include <nvrhi/nvrhi.h>
#include <donut/engine/CommonRenderPasses.h>
#include <donut/engine/Scene.h>
#include <donut/engine/ShaderFactory.h>
#include <donut/engine/View.h>
#include <donut/app/Camera.h>
#include <donut/render/DrawStrategy.h>
#include <memory>

namespace scene_bench
{
    // donut sorts opaque draws by heap address, so coplanar triangles can differ from one process to the next (one pixel is
    // enough to break B2). With the bench on, DemoMain uses this strategy: the same instances in a fixed order.
    class SceneOrderDrawStrategy : public donut::render::InstancedOpaqueDrawStrategy
    {
    public:
        using donut::render::InstancedOpaqueDrawStrategy::InstancedOpaqueDrawStrategy;
        void PrepareForView(const donut::engine::IView* view,
                            std::vector<const donut::engine::MeshInstance*>& instancesToDraw) override;
    };

    class Bench
    {
    public:
        struct Targets
        {
            nvrhi::ITexture* depth;
            nvrhi::ITexture* motion;
        };

        // Null when the variable is unset or empty (nothing of the bench exists then).
        static std::unique_ptr<Bench> FromEnvironment(nvrhi::IDevice* device,
            std::shared_ptr<donut::engine::CommonRenderPasses> passes, std::shared_ptr<donut::engine::ShaderFactory> shaders);
        ~Bench();

        void SceneLoaded(donut::engine::Scene& scene, std::shared_ptr<donut::engine::DirectionalLight> sun);
        void SceneUnloading();

        // CPU step, before the views are set up: scene frame number, camera.
        void Advance(donut::app::FPSCamera& camera);
        // False on the first scene frame and at a camera cut: the game has no valid previous view then.
        bool HistoryValid() const;
        // True once, when resize=N asks for the window to change size.
        bool TakeResize(int& width, int& height);
        // After the command list is opened: moving meshes and lights.
        void Apply(nvrhi::ICommandList* commandList, donut::engine::Scene& scene);
        void DrawOpaque(nvrhi::ICommandList* commandList, const donut::engine::IView& view, const donut::engine::IView& previous,
                        nvrhi::IFramebuffer* gbuffer);
        void DrawTransparent(nvrhi::ICommandList* commandList, const donut::engine::IView& view,
                             const donut::engine::IView& previous, nvrhi::IFramebuffer* forward);
        // Keeps the picture before the HUD, then draws the bench HUD.
        void DrawHud(nvrhi::ICommandList* commandList, const donut::engine::IView& view, nvrhi::IFramebuffer* backBuffer);
        // Last commands of the frame: copy the layers of a dump frame.
        void Capture(nvrhi::ICommandList* commandList, const Targets& targets, const donut::engine::IView& view,
                     const donut::engine::IView& previous, nvrhi::IFramebuffer* backBuffer);
        // After the command list was executed: read back, compose the truth, write. True when the demo should close.
        bool Finish();

    private:
        Bench();
        struct Impl;
        std::unique_ptr<Impl> m;
    };
}
