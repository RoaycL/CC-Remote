#pragma once

#include <windows.h>

inline DWORD MdWindowsBuild() {
  static const DWORD build = [] {
    auto ntdll = GetModuleHandleW(L"ntdll.dll");
    if (!ntdll) return DWORD{0};
    using RtlGetVersionFn = LONG(WINAPI*)(OSVERSIONINFOW*);
    auto version = reinterpret_cast<RtlGetVersionFn>(
        GetProcAddress(ntdll, "RtlGetVersion"));
    OSVERSIONINFOW info{};
    info.dwOSVersionInfoSize = sizeof(info);
    return version && version(&info) == 0 && info.dwMajorVersion >= 10
               ? info.dwBuildNumber
               : DWORD{0};
  }();
  return build;
}
