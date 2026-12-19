// flipshim: dxgi.dll proxy that upgrades legacy blt-model swapchains
// (DXGI_SWAP_EFFECT_DISCARD) to flip model (DXGI_SWAP_EFFECT_FLIP_DISCARD).
// SEQUENTIAL is left alone: apps may rely on its back-buffer preservation.
//
// Why: on Helios the app renders on the Helios render-only adapter while the
// display (LG IDD) owns the VidPn source, so dxgkrnl services blt presents with
// a synchronous GDI CPU copy (BltViaGDI) after the KMD waits for the frame's
// GPU fence: ~1.3ms/Mpix of app-thread time and no CPU/GPU overlap. Flip-model
// presents go through DWM composition instead and keep frames in flight.
//
// Drop dxgi.dll next to the game's exe. Everything else is forwarded to
// C:\Windows\System32\dxgi.dll. Log: %TEMP%\flipshim.log (or FLIPSHIM_LOG=<path>).
// Disable without removing: put an empty flipshim.off next to it, or FLIPSHIM_DISABLE=1.
//
// Not upgraded (left as-is): MSAA back buffers (flip model forbids them) and
// *_SRGB back-buffer formats (flip model requires the non-sRGB format plus an
// sRGB RTV, which the app would have to create itself).
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <dxgi1_2.h>
#include <stdio.h>
#include <stdlib.h>
#include <share.h>
#include <mmsystem.h>
#pragma comment(lib, "winmm.lib")

#if defined(_M_IX86)
#pragma comment(linker, "/export:ApplyCompatResolutionQuirking=C:\\Windows\\SysWOW64\\dxgi.ApplyCompatResolutionQuirking,@1")
#pragma comment(linker, "/export:CompatString=C:\\Windows\\SysWOW64\\dxgi.CompatString,@2")
#pragma comment(linker, "/export:CompatValue=C:\\Windows\\SysWOW64\\dxgi.CompatValue,@3")
#pragma comment(linker, "/export:DXGIDumpJournal=C:\\Windows\\SysWOW64\\dxgi.DXGIDumpJournal,@4")
#pragma comment(linker, "/export:PIXBeginCapture=C:\\Windows\\SysWOW64\\dxgi.PIXBeginCapture,@5")
#pragma comment(linker, "/export:PIXEndCapture=C:\\Windows\\SysWOW64\\dxgi.PIXEndCapture,@6")
#pragma comment(linker, "/export:PIXGetCaptureState=C:\\Windows\\SysWOW64\\dxgi.PIXGetCaptureState,@7")
#pragma comment(linker, "/export:SetAppCompatStringPointer=C:\\Windows\\SysWOW64\\dxgi.SetAppCompatStringPointer,@8")
#pragma comment(linker, "/export:UpdateHMDEmulationStatus=C:\\Windows\\SysWOW64\\dxgi.UpdateHMDEmulationStatus,@9")
#pragma comment(linker, "/export:CreateDXGIFactory1=_Shim_CreateDXGIFactory1@8,@10")
#pragma comment(linker, "/export:CreateDXGIFactory2=_Shim_CreateDXGIFactory2@12,@11")
#pragma comment(linker, "/export:CreateDXGIFactory=_Shim_CreateDXGIFactory@8,@12")
#pragma comment(linker, "/export:DXGID3D10CreateDevice=C:\\Windows\\SysWOW64\\dxgi.DXGID3D10CreateDevice,@13")
#pragma comment(linker, "/export:DXGID3D10CreateLayeredDevice=C:\\Windows\\SysWOW64\\dxgi.DXGID3D10CreateLayeredDevice,@14")
#pragma comment(linker, "/export:DXGID3D10GetLayeredDeviceSize=C:\\Windows\\SysWOW64\\dxgi.DXGID3D10GetLayeredDeviceSize,@15")
#pragma comment(linker, "/export:DXGID3D10RegisterLayers=C:\\Windows\\SysWOW64\\dxgi.DXGID3D10RegisterLayers,@16")
#pragma comment(linker, "/export:DXGIDeclareAdapterRemovalSupport=C:\\Windows\\SysWOW64\\dxgi.DXGIDeclareAdapterRemovalSupport,@17")
#pragma comment(linker, "/export:DXGIDisableVBlankVirtualization=C:\\Windows\\SysWOW64\\dxgi.DXGIDisableVBlankVirtualization,@18")
#pragma comment(linker, "/export:DXGIGetDebugInterface1=C:\\Windows\\SysWOW64\\dxgi.DXGIGetDebugInterface1,@19")
#pragma comment(linker, "/export:DXGIReportAdapterConfiguration=C:\\Windows\\SysWOW64\\dxgi.DXGIReportAdapterConfiguration,@20")
#else
#pragma comment(linker, "/export:ApplyCompatResolutionQuirking=C:\\Windows\\System32\\dxgi.ApplyCompatResolutionQuirking,@1")
#pragma comment(linker, "/export:CompatString=C:\\Windows\\System32\\dxgi.CompatString,@2")
#pragma comment(linker, "/export:CompatValue=C:\\Windows\\System32\\dxgi.CompatValue,@3")
#pragma comment(linker, "/export:DXGIDumpJournal=C:\\Windows\\System32\\dxgi.DXGIDumpJournal,@4")
#pragma comment(linker, "/export:PIXBeginCapture=C:\\Windows\\System32\\dxgi.PIXBeginCapture,@5")
#pragma comment(linker, "/export:PIXEndCapture=C:\\Windows\\System32\\dxgi.PIXEndCapture,@6")
#pragma comment(linker, "/export:PIXGetCaptureState=C:\\Windows\\System32\\dxgi.PIXGetCaptureState,@7")
#pragma comment(linker, "/export:SetAppCompatStringPointer=C:\\Windows\\System32\\dxgi.SetAppCompatStringPointer,@8")
#pragma comment(linker, "/export:UpdateHMDEmulationStatus=C:\\Windows\\System32\\dxgi.UpdateHMDEmulationStatus,@9")
#pragma comment(linker, "/export:CreateDXGIFactory=Shim_CreateDXGIFactory,@10")
#pragma comment(linker, "/export:CreateDXGIFactory1=Shim_CreateDXGIFactory1,@11")
#pragma comment(linker, "/export:CreateDXGIFactory2=Shim_CreateDXGIFactory2,@12")
#pragma comment(linker, "/export:DXGID3D10CreateDevice=C:\\Windows\\System32\\dxgi.DXGID3D10CreateDevice,@13")
#pragma comment(linker, "/export:DXGID3D10CreateLayeredDevice=C:\\Windows\\System32\\dxgi.DXGID3D10CreateLayeredDevice,@14")
#pragma comment(linker, "/export:DXGID3D10GetLayeredDeviceSize=C:\\Windows\\System32\\dxgi.DXGID3D10GetLayeredDeviceSize,@15")
#pragma comment(linker, "/export:DXGID3D10RegisterLayers=C:\\Windows\\System32\\dxgi.DXGID3D10RegisterLayers,@16")
#pragma comment(linker, "/export:DXGIDeclareAdapterRemovalSupport=C:\\Windows\\System32\\dxgi.DXGIDeclareAdapterRemovalSupport,@17")
#pragma comment(linker, "/export:DXGIDisableVBlankVirtualization=C:\\Windows\\System32\\dxgi.DXGIDisableVBlankVirtualization,@18")
#pragma comment(linker, "/export:DXGIGetDebugInterface1=C:\\Windows\\System32\\dxgi.DXGIGetDebugInterface1,@19")
#pragma comment(linker, "/export:DXGIReportAdapterConfiguration=C:\\Windows\\System32\\dxgi.DXGIReportAdapterConfiguration,@20")
#endif

static HMODULE g_real;
static FILE* g_log;
static bool g_disabled;
static UINT g_maxLatency;
static double g_fpsCap;  // FLIPSHIM_FPSCAP=F: sleep+spin limiter in Present (0 = off)  // FLIPSHIM_MAXLATENCY=N: IDXGIDevice1::SetMaximumFrameLatency(N) on upgrade (0 = leave)
static SRWLOCK g_lock = SRWLOCK_INIT;

typedef HRESULT(WINAPI* PFN_CF)(REFIID, void**);
typedef HRESULT(WINAPI* PFN_CF2)(UINT, REFIID, void**);
typedef HRESULT(STDMETHODCALLTYPE* PFN_CSC)(IDXGIFactory*, IUnknown*, DXGI_SWAP_CHAIN_DESC*, IDXGISwapChain**);
typedef HRESULT(STDMETHODCALLTYPE* PFN_CSCH)(IDXGIFactory2*, IUnknown*, HWND, const DXGI_SWAP_CHAIN_DESC1*,
    const DXGI_SWAP_CHAIN_FULLSCREEN_DESC*, IDXGIOutput*, IDXGISwapChain1**);
typedef HRESULT(STDMETHODCALLTYPE* PFN_PR)(IDXGISwapChain*, UINT, UINT);
static PFN_PR g_origPresent;
typedef HRESULT(STDMETHODCALLTYPE* PFN_RB)(IDXGISwapChain*, UINT, UINT, UINT, DXGI_FORMAT, UINT);
static PFN_RB g_origRB;
static PFN_CSC g_origCSC;
static PFN_CSCH g_origCSCH;
static void hookSwapChain(void* sc);

static void logf(const char* fmt, ...) {
  if (!g_log) return;
  // One line at a time: several threads (and swapchains) log.
  static SRWLOCK logLock = SRWLOCK_INIT;
  AcquireSRWLockExclusive(&logLock);
  SYSTEMTIME st; GetSystemTime(&st);
  fprintf(g_log, "%02u:%02u:%02u.%03u ", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds);
  va_list ap; va_start(ap, fmt); vfprintf(g_log, fmt, ap); va_end(ap); fflush(g_log);
  ReleaseSRWLockExclusive(&logLock);
}

static void init() {
  static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
  InitOnceExecuteOnce(&once, [](PINIT_ONCE, PVOID, PVOID*) -> BOOL {
    // Log: FLIPSHIM_LOG, else %TEMP%\flipshim.log (a few lines per swapchain).
    char p[MAX_PATH];
    if (!GetEnvironmentVariableA("FLIPSHIM_LOG", p, sizeof(p))) {
      DWORD n = GetTempPathA(MAX_PATH, p);
      if (n && n < MAX_PATH - 16) strcat_s(p, "flipshim.log"); else p[0] = 0;
    }
    if (p[0]) g_log = _fsopen(p, "a", _SH_DENYNO);
    // Off switch: FLIPSHIM_DISABLE=1, or a file named flipshim.off next to this dll.
    char d[8];
    g_disabled = GetEnvironmentVariableA("FLIPSHIM_DISABLE", d, sizeof(d)) && d[0] == '1';
    HMODULE self = nullptr;
    GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR)&init, &self);
    char off[MAX_PATH];
    if (self && GetModuleFileNameA(self, off, MAX_PATH)) {
      char* slash = strrchr(off, '\\');
      if (slash && (size_t)(slash - off) < MAX_PATH - 16) {
        strcpy_s(slash + 1, MAX_PATH - (slash + 1 - off), "flipshim.off");
        if (GetFileAttributesA(off) != INVALID_FILE_ATTRIBUTES) g_disabled = true;
      }
    }
    char lat[16];
    if (GetEnvironmentVariableA("FLIPSHIM_MAXLATENCY", lat, sizeof(lat))) g_maxLatency = (UINT)atoi(lat);
    char cap[16];
    if (GetEnvironmentVariableA("FLIPSHIM_FPSCAP", cap, sizeof(cap))) g_fpsCap = atof(cap);
    if (g_fpsCap > 0) timeBeginPeriod(1);
    char sys[MAX_PATH]; GetSystemDirectoryA(sys, MAX_PATH); strcat_s(sys, "\\dxgi.dll");
    g_real = LoadLibraryA(sys);
    char exe[MAX_PATH]; GetModuleFileNameA(nullptr, exe, MAX_PATH);
    logf("flipshim loaded into %s (real=%p disabled=%d)\n", exe, (void*)g_real, (int)g_disabled);
    return TRUE;
  }, nullptr, nullptr);
}

static void applyLatency(IUnknown* dev) {
  if (!g_maxLatency || !dev) return;
  IDXGIDevice1* d1 = nullptr;
  if (SUCCEEDED(dev->QueryInterface(__uuidof(IDXGIDevice1), (void**)&d1)) && d1) {
    HRESULT hr = d1->SetMaximumFrameLatency(g_maxLatency);
    logf("SetMaximumFrameLatency(%u) hr=0x%08lx\n", g_maxLatency, hr);
    d1->Release();
  }
}

static bool isSrgb(DXGI_FORMAT f) {
  return f == DXGI_FORMAT_R8G8B8A8_UNORM_SRGB || f == DXGI_FORMAT_B8G8R8A8_UNORM_SRGB || f == DXGI_FORMAT_B8G8R8X8_UNORM_SRGB;
}
static bool flipFormatOk(DXGI_FORMAT f) {
  return f == DXGI_FORMAT_R8G8B8A8_UNORM || f == DXGI_FORMAT_B8G8R8A8_UNORM ||
         f == DXGI_FORMAT_R16G16B16A16_FLOAT || f == DXGI_FORMAT_R10G10B10A2_UNORM;
}

static HRESULT STDMETHODCALLTYPE Hook_CreateSwapChain(IDXGIFactory* self, IUnknown* dev, DXGI_SWAP_CHAIN_DESC* desc, IDXGISwapChain** out) {
  if (!desc || g_disabled) return g_origCSC(self, dev, desc, out);
  DXGI_SWAP_CHAIN_DESC d = *desc;
  const char* why = nullptr;
  if (d.SwapEffect != DXGI_SWAP_EFFECT_DISCARD) why = d.SwapEffect == DXGI_SWAP_EFFECT_SEQUENTIAL ? "SEQUENTIAL (preserves contents)" : "already flip";
  else if (d.SampleDesc.Count > 1) why = "MSAA back buffer";
  else if (isSrgb(d.BufferDesc.Format)) why = "sRGB back buffer";
  else if (!flipFormatOk(d.BufferDesc.Format) && d.BufferDesc.Format != DXGI_FORMAT_UNKNOWN) why = "format";
  if (!why) {
    d.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    if (d.BufferCount < 2) d.BufferCount = 2;
    d.BufferUsage &= ~DXGI_USAGE_DISCARD_ON_PRESENT;
    HRESULT hr = g_origCSC(self, dev, &d, out);
    logf("CreateSwapChain %ux%u fmt=%d buffers=%u->%u effect=%d->%d windowed=%d flags=0x%x hr=0x%08lx\n",
         desc->BufferDesc.Width, desc->BufferDesc.Height, desc->BufferDesc.Format, desc->BufferCount, d.BufferCount,
         desc->SwapEffect, d.SwapEffect, desc->Windowed, desc->Flags, hr);
    if (SUCCEEDED(hr)) { hookSwapChain(out ? *out : nullptr); applyLatency(dev); return hr; }
    logf("  upgrade failed, retrying with the original desc\n");
  } else {
    logf("CreateSwapChain %ux%u fmt=%d effect=%d samples=%u: not upgraded (%s)\n", d.BufferDesc.Width, d.BufferDesc.Height,
         d.BufferDesc.Format, d.SwapEffect, d.SampleDesc.Count, why);
  }
  return g_origCSC(self, dev, desc, out);
}

static HRESULT STDMETHODCALLTYPE Hook_CreateSwapChainForHwnd(IDXGIFactory2* self, IUnknown* dev, HWND hwnd, const DXGI_SWAP_CHAIN_DESC1* desc,
    const DXGI_SWAP_CHAIN_FULLSCREEN_DESC* fs, IDXGIOutput* out, IDXGISwapChain1** sc) {
  if (!desc || g_disabled) return g_origCSCH(self, dev, hwnd, desc, fs, out, sc);
  DXGI_SWAP_CHAIN_DESC1 d = *desc;
  if (d.SwapEffect == DXGI_SWAP_EFFECT_DISCARD &&
      d.SampleDesc.Count <= 1 && !isSrgb(d.Format) && (flipFormatOk(d.Format) || d.Format == DXGI_FORMAT_UNKNOWN)) {
    d.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    if (d.BufferCount < 2) d.BufferCount = 2;
    d.BufferUsage &= ~DXGI_USAGE_DISCARD_ON_PRESENT;
    if (d.Scaling == DXGI_SCALING_STRETCH) { /* allowed for flip */ }
    HRESULT hr = g_origCSCH(self, dev, hwnd, &d, fs, out, sc);
    logf("CreateSwapChainForHwnd %ux%u fmt=%d buffers=%u->%u effect=%d->%d hr=0x%08lx\n", desc->Width, desc->Height, desc->Format,
         desc->BufferCount, d.BufferCount, desc->SwapEffect, d.SwapEffect, hr);
    if (SUCCEEDED(hr)) { hookSwapChain(sc ? *sc : nullptr); applyLatency(dev); return hr; }
    logf("  upgrade failed, retrying with the original desc\n");
  }
  return g_origCSCH(self, dev, hwnd, desc, fs, out, sc);
}

static void patchSlot(void** vtbl, int idx, void* hook, void** orig);

// Flip-model swapchains reject BufferCount 1, which legacy apps pass to
// ResizeBuffers because that is what they created; clamp it to 2.
static HRESULT STDMETHODCALLTYPE Hook_ResizeBuffers(IDXGISwapChain* sc, UINT count, UINT w, UINT h, DXGI_FORMAT fmt, UINT flags) {
  if (count == 1) {
    DXGI_SWAP_CHAIN_DESC d;
    if (SUCCEEDED(sc->GetDesc(&d)) && (d.SwapEffect == DXGI_SWAP_EFFECT_FLIP_DISCARD || d.SwapEffect == DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL))
      count = 2;
  }
  HRESULT hr = g_origRB(sc, count, w, h, fmt, flags);
  logf("ResizeBuffers count=%u %ux%u fmt=%d flags=0x%x hr=0x%08lx\n", count, w, h, fmt, flags, hr);
  return hr;
}

// Each swapchain gets its own pacing slot: one shared deadline made two
// swapchains (or two threads) split the cap between them.
struct PaceSlot { IDXGISwapChain* sc; LONGLONG next; };
static PaceSlot g_pace[8];
static SRWLOCK g_paceLock = SRWLOCK_INIT;

static HRESULT STDMETHODCALLTYPE Hook_Present(IDXGISwapChain* sc, UINT sync, UINT flags) {
  if (g_fpsCap > 0 && !(flags & DXGI_PRESENT_TEST)) {
    static LARGE_INTEGER freq;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    const LONGLONG per = (LONGLONG)(freq.QuadPart / g_fpsCap);
    LARGE_INTEGER t; QueryPerformanceCounter(&t);
    // Claim this swapchain's next deadline (reusing the oldest slot if full).
    AcquireSRWLockExclusive(&g_paceLock);
    PaceSlot* slot = nullptr;
    for (PaceSlot& p : g_pace) if (p.sc == sc) { slot = &p; break; }
    if (!slot) {
      slot = &g_pace[0];
      for (PaceSlot& p : g_pace) if (!p.sc || p.next < slot->next) slot = &p;
      slot->sc = sc; slot->next = 0;
    }
    if (!slot->next || slot->next < t.QuadPart - per) slot->next = t.QuadPart;
    const LONGLONG due = slot->next;
    slot->next += per;
    ReleaseSRWLockExclusive(&g_paceLock);
    for (;;) {
      QueryPerformanceCounter(&t);
      LONGLONG left = due - t.QuadPart;
      if (left <= 0) break;
      if (left * 1000 / freq.QuadPart > 2) Sleep(1);
    }
  }
  return g_origPresent(sc, sync, flags);
}

static void hookSwapChain(void* sc) {
  if (!sc || g_disabled) return;
  AcquireSRWLockExclusive(&g_lock);
  void** vtbl = *(void***)sc;
  if (vtbl[13] != (void*)Hook_ResizeBuffers) patchSlot(vtbl, 13, (void*)Hook_ResizeBuffers, (void**)&g_origRB);
  if (g_fpsCap > 0 && vtbl[8] != (void*)Hook_Present) patchSlot(vtbl, 8, (void*)Hook_Present, (void**)&g_origPresent);
  ReleaseSRWLockExclusive(&g_lock);
}

static void patchSlot(void** vtbl, int idx, void* hook, void** orig) {
  void* cur = vtbl[idx];
  if (cur == hook) return;
  // One saved original per slot: a second class with a different implementation
  // (a debug factory, an overlay's wrapper) would make the hook call the wrong
  // class's method, so leave that vtable alone.
  if (*orig && *orig != cur) {
    logf("not patching vtbl %p[%d]: another class is already patched\n", (void*)vtbl, idx);
    return;
  }
  DWORD old;
  if (!VirtualProtect(&vtbl[idx], sizeof(void*), PAGE_EXECUTE_READWRITE, &old)) return;
  // Other threads may call through this vtable right now: the original must be
  // visible before the hook that reads it (interlocked = full barrier).
  InterlockedExchangePointer(orig, cur);
  InterlockedExchangePointer(&vtbl[idx], hook);
  VirtualProtect(&vtbl[idx], sizeof(void*), old, &old);
}

// Every DXGI factory class shares a vtable; patch the slots once. A factory
// returned later of a different class (unlikely) is patched on its own creation.
static void patchFactory(void* f) {
  // Disabled means hands off: don't touch dxgi.dll's vtables at all.
  if (!f || g_disabled) return;
  AcquireSRWLockExclusive(&g_lock);
  // The caller may have asked for any interface (IUnknown, a tear-off): slot 10 is
  // CreateSwapChain only in an IDXGIFactory vtable.
  IDXGIFactory* f1 = nullptr;
  if (SUCCEEDED(((IUnknown*)f)->QueryInterface(__uuidof(IDXGIFactory), (void**)&f1)) && f1) {
    void** vtbl = *(void***)f1;
    if (vtbl[10] != (void*)Hook_CreateSwapChain) {
      patchSlot(vtbl, 10, (void*)Hook_CreateSwapChain, (void**)&g_origCSC);
      logf("patched IDXGIFactory::CreateSwapChain (vtbl %p)\n", (void*)vtbl);
    }
    f1->Release();
  }
  IDXGIFactory2* f2 = nullptr;
  if (SUCCEEDED(((IUnknown*)f)->QueryInterface(__uuidof(IDXGIFactory2), (void**)&f2)) && f2) {
    void** v2 = *(void***)f2;
    if (v2[15] != (void*)Hook_CreateSwapChainForHwnd) patchSlot(v2, 15, (void*)Hook_CreateSwapChainForHwnd, (void**)&g_origCSCH);
    f2->Release();
  }
  ReleaseSRWLockExclusive(&g_lock);
}

extern "C" HRESULT WINAPI Shim_CreateDXGIFactory(REFIID riid, void** pp) {
  init();
  auto fn = g_real ? (PFN_CF)GetProcAddress(g_real, "CreateDXGIFactory") : nullptr;
  HRESULT hr = fn ? fn(riid, pp) : E_FAIL;
  if (SUCCEEDED(hr) && pp) patchFactory(*pp);
  return hr;
}
extern "C" HRESULT WINAPI Shim_CreateDXGIFactory1(REFIID riid, void** pp) {
  init();
  auto fn = g_real ? (PFN_CF)GetProcAddress(g_real, "CreateDXGIFactory1") : nullptr;
  HRESULT hr = fn ? fn(riid, pp) : E_FAIL;
  if (SUCCEEDED(hr) && pp) patchFactory(*pp);
  return hr;
}
extern "C" HRESULT WINAPI Shim_CreateDXGIFactory2(UINT flags, REFIID riid, void** pp) {
  init();
  auto fn = g_real ? (PFN_CF2)GetProcAddress(g_real, "CreateDXGIFactory2") : nullptr;
  HRESULT hr = fn ? fn(flags, riid, pp) : E_FAIL;
  if (SUCCEEDED(hr) && pp) patchFactory(*pp);
  return hr;
}

BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID) {
  if (reason == DLL_PROCESS_ATTACH) DisableThreadLibraryCalls(h);
  return TRUE;
}
