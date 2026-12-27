#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  bool is_popup = false;
  bool start_minimized = false;
  for (const auto& arg : command_line_arguments) {
    if (arg == "--popup") {
      is_popup = true;
    } else if (arg == "--minimized") {
      start_minimized = true;
    }
  }

  HANDLE single_instance_mutex = nullptr;
#ifdef _DEBUG
  const wchar_t* kMutexName = L"Local\\PakDM_SingleInstance_Mutex_Debug";
  const wchar_t* kMainTitle = L"PakDM [DEBUG] - Pak Download Manager";
  const wchar_t* kPopupTitle = L"PakDM [DEBUG] - Capture";
#elif defined(_PAKDM_PROFILE)
  const wchar_t* kMutexName = L"Local\\PakDM_SingleInstance_Mutex_Profile";
  const wchar_t* kMainTitle = L"PakDM [PROFILE] - Pak Download Manager";
  const wchar_t* kPopupTitle = L"PakDM [PROFILE] - Capture";
#else
  const wchar_t* kMutexName = L"Local\\PakDM_SingleInstance_Mutex";
  const wchar_t* kMainTitle = L"PakDM - Pak Download Manager";
  const wchar_t* kPopupTitle = L"PakDM - Capture";
#endif
  if (!is_popup) {
    single_instance_mutex = CreateMutexW(nullptr, FALSE, kMutexName);
    if (single_instance_mutex != nullptr &&
        GetLastError() == ERROR_ALREADY_EXISTS) {
      if (!start_minimized) {
        HWND existing = FindWindowW(nullptr, kMainTitle);
        if (existing != nullptr) {
          ShowWindow(existing, SW_RESTORE);
          SetForegroundWindow(existing);
        }
      }
      CloseHandle(single_instance_mutex);
      ::CoUninitialize();
      return EXIT_SUCCESS;
    }
  }

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, is_popup, start_minimized);
  int sw = GetSystemMetrics(SM_CXSCREEN);
  int sh = GetSystemMetrics(SM_CYSCREEN);
  int w = is_popup ? 560 : 1280;
  int h = is_popup ? 520 : 720;
  Win32Window::Point origin(is_popup ? (sw - w) / 2 : 10,
                            is_popup ? (sh - h) / 2 : 10);
  Win32Window::Size size(w, h);
  if (!window.Create(is_popup ? kPopupTitle : kMainTitle, origin, size)) {
    if (single_instance_mutex != nullptr) CloseHandle(single_instance_mutex);
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
