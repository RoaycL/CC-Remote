// Build with MSVC beside the staged md_winui.dll using /MANIFEST:EMBED and
// /MANIFESTINPUT with the runner's runner.exe.manifest. Then run
// stage_resources.py package test_winui_islands.exe x64. Pass a fresh temporary
// directory for the test's APPDATA so each run starts with a clean startup marker.
#include "md_winui.h"

#include <cstdio>

#pragma comment(lib, "user32.lib")

int wmain(int argc, wchar_t** argv) {
  if (argc != 2 || !SetEnvironmentVariableW(L"APPDATA", argv[1])) {
    std::fputs("Usage: test_winui_islands.exe <temporary directory>\n", stderr);
    return 1;
  }
  if (!SetDefaultDllDirectories(
          LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32)) {
    std::fprintf(stderr, "SetDefaultDllDirectories failed (%lu)\n", GetLastError());
    return 1;
  }
  const HMODULE dll = LoadLibraryW(L"md_winui.dll");
  if (!dll) {
    std::fprintf(stderr, "Loading md_winui.dll failed (%lu)\n", GetLastError());
    return 1;
  }
  const auto init =
      reinterpret_cast<md_winui_init_fn>(GetProcAddress(dll, "md_winui_init"));
  const auto attach =
      reinterpret_cast<md_winui_attach_fn>(GetProcAddress(dll, "md_winui_attach"));
  const auto topbar = reinterpret_cast<md_winui_topbar_hwnd_fn>(
      GetProcAddress(dll, "md_winui_topbar_hwnd"));
  const auto page = reinterpret_cast<md_winui_page_hwnd_fn>(
      GetProcAddress(dll, "md_winui_page_hwnd"));
  const auto shutdown = reinterpret_cast<md_winui_shutdown_fn>(
      GetProcAddress(dll, "md_winui_shutdown"));
  if (!init || !attach || !topbar || !page || !shutdown) {
    std::fputs("Missing WinUI DLL exports\n", stderr);
    return 1;
  }

  const HWND host = CreateWindowExW(
      0, L"STATIC", L"WinUI island test", WS_OVERLAPPEDWINDOW, 0, 0, 800, 600,
      nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!host) {
    std::fprintf(stderr, "Creating the host window failed (%lu)\n", GetLastError());
    return 1;
  }
  const bool initialized = init() != 0;
  const bool attached = initialized && IsChild(host, attach(host)) &&
                        IsChild(host, topbar()) && IsChild(host, page());
  if (initialized) shutdown();
  DestroyWindow(host);
  if (!attached) {
    std::fputs("WinUI shell did not attach all three islands. See md_winui.log.\n", stderr);
    return 1;
  }
  return 0;
}
