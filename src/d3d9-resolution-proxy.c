/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this file,
 * You can obtain one at https://mozilla.org/MPL/2.0/.
 */

#define WIN32_LEAN_AND_MEAN
#define COBJMACROS
#include <windows.h>
#include <d3d9.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>

extern IMAGE_DOS_HEADER __ImageBase;

typedef IDirect3D9 *(WINAPI *Direct3DCreate9Proc)(UINT);
typedef HRESULT (WINAPI *CreateDeviceProc)(IDirect3D9 *, UINT, D3DDEVTYPE, HWND,
    DWORD, D3DPRESENT_PARAMETERS *, IDirect3DDevice9 **);
typedef HRESULT (WINAPI *ResetProc)(IDirect3DDevice9 *, D3DPRESENT_PARAMETERS *);
typedef int (WINAPI *PerfBeginEventProc)(D3DCOLOR, LPCWSTR);
typedef int (WINAPI *PerfEndEventProc)(void);
typedef DWORD (WINAPI *PerfGetStatusProc)(void);
typedef BOOL (WINAPI *PerfQueryRepeatFrameProc)(void);
typedef void (WINAPI *PerfSetMarkerProc)(D3DCOLOR, LPCWSTR);
typedef void (WINAPI *PerfSetOptionsProc)(DWORD);
typedef void (WINAPI *PerfSetRegionProc)(D3DCOLOR, LPCWSTR);

static HMODULE real_module;
static Direct3DCreate9Proc real_create9;
static CreateDeviceProc real_create_device;
static ResetProc real_reset;
static PerfBeginEventProc real_perf_begin;
static PerfEndEventProc real_perf_end;
static PerfGetStatusProc real_perf_status;
static PerfQueryRepeatFrameProc real_perf_repeat;
static PerfSetMarkerProc real_perf_marker;
static PerfSetOptionsProc real_perf_options;
static PerfSetRegionProc real_perf_region;
static LONG reset_call_count;
static UINT last_logged_width;
static UINT last_logged_height;
static BOOL last_logged_windowed;
static BOOL has_last_logged_parameters;

static void write_log(const char *format, ...)
{
    char path[MAX_PATH * 4];
    DWORD path_length = GetEnvironmentVariableA("MCSM_D3D9_LOG", path, sizeof(path));
    if (!path_length || path_length >= sizeof(path)) return;

    char message[512];
    va_list args;
    va_start(args, format);
    int length = vsnprintf(message, sizeof(message) - 1, format, args);
    va_end(args);
    if (length <= 0) return;
    if ((size_t)length >= sizeof(message) - 1) length = (int)sizeof(message) - 2;
    message[length++] = '\n';

    HANDLE file = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written = 0;
    WriteFile(file, message, (DWORD)length, &written, NULL);
    CloseHandle(file);
}

static BOOL load_real_d3d9(void)
{
    if (real_module) return TRUE;

    wchar_t path[MAX_PATH];
    DWORD length = GetModuleFileNameW((HMODULE)&__ImageBase, path, ARRAYSIZE(path));
    if (!length || length >= ARRAYSIZE(path)) return FALSE;
    wchar_t *slash = wcsrchr(path, L'\\');
    if (!slash) return FALSE;
    wcscpy(slash + 1, L"d3d9-real.dll");
    real_module = LoadLibraryW(path);
    if (!real_module) {
        write_log("Could not load DXVK from the adjacent d3d9-real.dll (error %lu).", GetLastError());
        return FALSE;
    }

    real_create9 = (Direct3DCreate9Proc)GetProcAddress(real_module, "Direct3DCreate9");
    real_perf_begin = (PerfBeginEventProc)GetProcAddress(real_module, "D3DPERF_BeginEvent");
    real_perf_end = (PerfEndEventProc)GetProcAddress(real_module, "D3DPERF_EndEvent");
    real_perf_status = (PerfGetStatusProc)GetProcAddress(real_module, "D3DPERF_GetStatus");
    real_perf_repeat = (PerfQueryRepeatFrameProc)GetProcAddress(real_module, "D3DPERF_QueryRepeatFrame");
    real_perf_marker = (PerfSetMarkerProc)GetProcAddress(real_module, "D3DPERF_SetMarker");
    real_perf_options = (PerfSetOptionsProc)GetProcAddress(real_module, "D3DPERF_SetOptions");
    real_perf_region = (PerfSetRegionProc)GetProcAddress(real_module, "D3DPERF_SetRegion");

    if (!real_create9) {
        write_log("DXVK does not export Direct3DCreate9 (error %lu).", GetLastError());
        return FALSE;
    }
    write_log("Loaded DXVK; preserving the game's backbuffer size and using windowed swapchains.");
    return TRUE;
}

static BOOL patch_vtable(void *object, UINT slot, void *replacement, void **original)
{
    if (!object) return FALSE;
    void **vtable = *(void ***)object;
    if (!vtable) return FALSE;
    void **entry = &vtable[slot];
    DWORD old_protection = 0;
    if (!VirtualProtect(entry, sizeof(*entry), PAGE_EXECUTE_READWRITE, &old_protection)) return FALSE;
    if (*entry != replacement) {
        if (!*original) *original = *entry;
        *entry = replacement;
        FlushInstructionCache(GetCurrentProcess(), entry, sizeof(*entry));
    }
    DWORD ignored = 0;
    VirtualProtect(entry, sizeof(*entry), old_protection, &ignored);
    return TRUE;
}

static void keep_windowed(const char *operation, D3DPRESENT_PARAMETERS *parameters)
{
    if (!parameters) return;
    BOOL old_windowed = parameters->Windowed;
    parameters->Windowed = TRUE;
    parameters->FullScreen_RefreshRateInHz = 0;
    if (!old_windowed) {
        write_log("%s requested %u x %u fullscreen; keeping that buffer size but using a windowed swapchain.",
                  operation, parameters->BackBufferWidth, parameters->BackBufferHeight);
    }
}

static void trace_parameters(const char *operation,
                             const D3DPRESENT_PARAMETERS *requested,
                             const D3DPRESENT_PARAMETERS *applied)
{
    LONG call = InterlockedIncrement(&reset_call_count);
    BOOL changed = !has_last_logged_parameters ||
                   requested->BackBufferWidth != last_logged_width ||
                   requested->BackBufferHeight != last_logged_height ||
                   requested->Windowed != last_logged_windowed;
    if (changed || call <= 8 || call % 120 == 0) {
        write_log("%s #%ld requested %u x %u (windowed=%d); applied %u x %u (windowed=%d).",
                  operation, call,
                  requested->BackBufferWidth, requested->BackBufferHeight,
                  requested->Windowed,
                  applied->BackBufferWidth, applied->BackBufferHeight,
                  applied->Windowed);
    }
    last_logged_width = requested->BackBufferWidth;
    last_logged_height = requested->BackBufferHeight;
    last_logged_windowed = requested->Windowed;
    has_last_logged_parameters = TRUE;
}

static HRESULT WINAPI reset_fixed(IDirect3DDevice9 *device,
                                  D3DPRESENT_PARAMETERS *parameters)
{
    if (!real_reset) return D3DERR_INVALIDCALL;
    if (!parameters) return real_reset(device, parameters);

    D3DPRESENT_PARAMETERS fixed = *parameters;
    keep_windowed("Reset", &fixed);
    trace_parameters("Reset", parameters, &fixed);
    HRESULT result = real_reset(device, &fixed);
    if (FAILED(result)) write_log("Reset #%ld failed with HRESULT 0x%08lx.", reset_call_count, (unsigned long)result);
    *parameters = fixed;
    return result;
}

static HRESULT WINAPI create_device_fixed(IDirect3D9 *direct3d, UINT adapter,
    D3DDEVTYPE type, HWND focus_window, DWORD flags,
    D3DPRESENT_PARAMETERS *parameters, IDirect3DDevice9 **device)
{
    if (!real_create_device) return D3DERR_INVALIDCALL;
    if (!parameters) return real_create_device(direct3d, adapter, type, focus_window,
                                                flags, parameters, device);

    D3DPRESENT_PARAMETERS fixed = *parameters;
    keep_windowed("CreateDevice", &fixed);
    trace_parameters("CreateDevice", parameters, &fixed);
    HRESULT result = real_create_device(direct3d, adapter, type, focus_window,
                                        flags, &fixed, device);
    *parameters = fixed;
    if (SUCCEEDED(result) && device && *device) {
        patch_vtable(*device, 16, (void *)reset_fixed, (void **)&real_reset);
    }
    return result;
}

__declspec(dllexport) IDirect3D9 *WINAPI Direct3DCreate9(UINT sdk_version)
{
    if (!load_real_d3d9()) return NULL;
    IDirect3D9 *direct3d = real_create9(sdk_version);
    if (direct3d) patch_vtable(direct3d, 16, (void *)create_device_fixed,
                               (void **)&real_create_device);
    return direct3d;
}

__declspec(dllexport) int WINAPI D3DPERF_BeginEvent(D3DCOLOR color, LPCWSTR name)
{
    if (!load_real_d3d9() || !real_perf_begin) return 0;
    return real_perf_begin(color, name);
}

__declspec(dllexport) int WINAPI D3DPERF_EndEvent(void)
{
    if (!load_real_d3d9() || !real_perf_end) return 0;
    return real_perf_end();
}

__declspec(dllexport) DWORD WINAPI D3DPERF_GetStatus(void)
{
    if (!load_real_d3d9() || !real_perf_status) return 0;
    return real_perf_status();
}

__declspec(dllexport) BOOL WINAPI D3DPERF_QueryRepeatFrame(void)
{
    if (!load_real_d3d9() || !real_perf_repeat) return FALSE;
    return real_perf_repeat();
}

__declspec(dllexport) void WINAPI D3DPERF_SetMarker(D3DCOLOR color, LPCWSTR name)
{
    if (load_real_d3d9() && real_perf_marker) real_perf_marker(color, name);
}

__declspec(dllexport) void WINAPI D3DPERF_SetOptions(DWORD options)
{
    if (load_real_d3d9() && real_perf_options) real_perf_options(options);
}

__declspec(dllexport) void WINAPI D3DPERF_SetRegion(D3DCOLOR color, LPCWSTR name)
{
    if (load_real_d3d9() && real_perf_region) real_perf_region(color, name);
}
