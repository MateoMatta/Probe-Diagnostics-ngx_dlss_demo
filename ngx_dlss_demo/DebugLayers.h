#pragma once

// E1.14e1 detector runs, off unless OPTISCALER_DEMO_DEBUG_LAYERS names a result file (or a control is asked for).
struct ID3D11Device;

namespace debug_layers
{
    bool requested();
    void enable();                          // before any D3D11 or D3D12 device exists
    void run_control(ID3D11Device* device); // deliberate misuse, only with OPTISCALER_DEMO_DEBUG_CONTROL
    void prepare_report(ID3D11Device* device); // before the application's device goes away
    void finish();                          // live objects and message counts, after the application's device is gone
}
