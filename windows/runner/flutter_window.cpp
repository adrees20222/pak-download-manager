#include "flutter_window.h"

#include <optional>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {
// Use the shell file object (CF_HDROP) and advertise COPY only.
// The shell owns the drag loop and releases it on Escape or mouse-up.
HRESULT DragCompletedFile(HWND window, const std::string& path) {
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                      path.c_str(), -1, nullptr, 0);
  if (count <= 1 || path.find('\0') != std::string::npos) return E_INVALIDARG;
  std::wstring wide(static_cast<size_t>(count), L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path.c_str(), -1, wide.data(), count);
  const DWORD attributes = GetFileAttributesW(wide.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES ||
      (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) {
    return HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
  }
  HRESULT hr = OleInitialize(nullptr);
  if (FAILED(hr)) return hr;
  {
    Microsoft::WRL::ComPtr<IShellItem> file;
    Microsoft::WRL::ComPtr<IDataObject> data;
    hr = SHCreateItemFromParsingName(wide.c_str(), nullptr, IID_PPV_ARGS(&file));
    if (SUCCEEDED(hr)) {
      hr = file->BindToHandler(nullptr, BHID_DataObject, IID_PPV_ARGS(&data));
    }
    if (SUCCEEDED(hr)) {
      DWORD effect = DROPEFFECT_NONE;
      hr = SHDoDragDrop(window, data.Get(), nullptr, DROPEFFECT_COPY, &effect);
    }
  }
  OleUninitialize();
  return hr;
}

constexpr UINT kTrayIconMsg = WM_APP + 101;
constexpr UINT kTrayId = 1;
constexpr UINT kMenuOpen = 1001;
constexpr UINT kMenuExit = 1002;
constexpr UINT kMenuPauseAll = 1003;
constexpr UINT kMenuResumeAll = 1004;
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool is_popup,
                             bool start_minimized)
    : project_(project),
      is_popup_(is_popup),
      start_minimized_(start_minimized) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  window_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "com.pakdm/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        HWND hwnd = GetHandle();
        if (call.method_name() == "dragCompletedFile") {
          const auto* value = std::get_if<std::string>(call.arguments());
          if (!value || FAILED(DragCompletedFile(hwnd, *value))) {
            result->Error("FILE_DRAG", "File unavailable for copying");
          } else {
            result->Success(flutter::EncodableValue(true));
          }
        } else if (call.method_name() == "isHidden") {
          result->Success(flutter::EncodableValue(!IsWindowVisible(hwnd)));
        } else if (call.method_name() == "showAndFocus" ||
                   call.method_name() == "showFullWindow") {
          int sw = GetSystemMetrics(SM_CXSCREEN);
          int sh = GetSystemMetrics(SM_CYSCREEN);
          int w = 1120;
          int h = 700;
          SetWindowPos(hwnd, HWND_TOP, (sw - w) / 2, (sh - h) / 2, w, h, SWP_SHOWWINDOW);
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "showPopupBox") {
          int sw = GetSystemMetrics(SM_CXSCREEN);
          int sh = GetSystemMetrics(SM_CYSCREEN);
          int w = 540;
          int h = 480;
          SetWindowPos(hwnd, HWND_TOP, (sw - w) / 2, (sh - h) / 2, w, h, SWP_SHOWWINDOW);
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "hideToTray") {
          ShowWindow(hwnd, SW_HIDE);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "focusPopupWindow") {
          struct EnumCtx {
            HWND mainHwnd;
            DWORD pid;
            HWND found;
          } ctx{hwnd, GetCurrentProcessId(), nullptr};
          EnumWindows(
              [](HWND w, LPARAM lp) -> BOOL {
                auto* c = reinterpret_cast<EnumCtx*>(lp);
                if (w == c->mainHwnd) return TRUE;
                DWORD pid = 0;
                GetWindowThreadProcessId(w, &pid);
                if (pid != c->pid) return TRUE;
                wchar_t cls[128] = {};
                GetClassNameW(w, cls, 128);
                if (wcsstr(cls, L"FLUTTER") != nullptr) {
                  c->found = w;
                  return FALSE;
                }
                return TRUE;
              },
              reinterpret_cast<LPARAM>(&ctx));
          if (ctx.found != nullptr) {
            int sw = GetSystemMetrics(SM_CXSCREEN);
            int sh = GetSystemMetrics(SM_CYSCREEN);
            int w = 560;
            int h = 520;
            ShowWindow(ctx.found, SW_RESTORE);
            SetWindowPos(ctx.found, HWND_TOPMOST, (sw - w) / 2, (sh - h) / 2, w,
                         h, SWP_SHOWWINDOW);
            SetWindowPos(ctx.found, HWND_NOTOPMOST, (sw - w) / 2, (sh - h) / 2,
                         w, h, SWP_SHOWWINDOW);
            SetForegroundWindow(ctx.found);
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Success(flutter::EncodableValue(false));
          }
        } else if (call.method_name() == "playAlertSound") {
          bool is_error = false;
          if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it = args->find(flutter::EncodableValue("isError"));
            if (it != args->end()) {
              if (const auto* b = std::get_if<bool>(&it->second)) {
                is_error = *b;
              }
            }
          }
          MessageBeep(is_error ? MB_ICONHAND : MB_ICONASTERISK);
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "showTrayBalloon") {
          std::string title = "Pak Download Manager";
          std::string body = "";
          bool is_error = false;
          bool play_sound = false;
          if (const auto* args = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto it_t = args->find(flutter::EncodableValue("title"));
            if (it_t != args->end()) {
              if (const auto* s = std::get_if<std::string>(&it_t->second)) title = *s;
            }
            auto it_b = args->find(flutter::EncodableValue("body"));
            if (it_b != args->end()) {
              if (const auto* s = std::get_if<std::string>(&it_b->second)) body = *s;
            }
            auto it_e = args->find(flutter::EncodableValue("isError"));
            if (it_e != args->end()) {
              if (const auto* b = std::get_if<bool>(&it_e->second)) is_error = *b;
            }
            auto it_s = args->find(flutter::EncodableValue("playSound"));
            if (it_s != args->end()) {
              if (const auto* b = std::get_if<bool>(&it_s->second)) play_sound = *b;
            }
          }
          auto to_wide = [](const std::string& s) -> std::wstring {
            if (s.empty()) return L"";
            int len = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, nullptr, 0);
            std::wstring out(len > 0 ? len - 1 : 0, L'\0');
            if (len > 0) MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, out.data(), len);
            return out;
          };
          NOTIFYICONDATAW nid{};
          nid.cbSize = sizeof(nid);
          nid.hWnd = hwnd;
          nid.uID = kTrayId;
          nid.uFlags = NIF_INFO;
          nid.dwInfoFlags = is_error ? NIIF_ERROR : NIIF_INFO;
          if (!play_sound) {
            nid.dwInfoFlags |= NIIF_NOSOUND;
          }
          wcsncpy_s(nid.szInfoTitle, to_wide(title).c_str(), _TRUNCATE);
          wcsncpy_s(nid.szInfo, to_wide(body).c_str(), _TRUNCATE);
          Shell_NotifyIconW(NIM_MODIFY, &nid);
          if (play_sound) {
            MessageBeep(is_error ? MB_ICONHAND : MB_ICONASTERISK);
          }
          result->Success(flutter::EncodableValue(true));
        } else if (call.method_name() == "focusWindowByTitle") {
          std::string target_title;
          if (const auto* s = std::get_if<std::string>(call.arguments())) {
            target_title = *s;
          }
          int len = MultiByteToWideChar(CP_UTF8, 0, target_title.c_str(), -1, nullptr, 0);
          std::wstring wtarget(len > 0 ? len - 1 : 0, L'\0');
          if (len > 0) MultiByteToWideChar(CP_UTF8, 0, target_title.c_str(), -1, wtarget.data(), len);

          struct TitleCtx {
            DWORD pid;
            std::wstring target;
            HWND found;
          } ctx{GetCurrentProcessId(), wtarget, nullptr};
          EnumWindows(
              [](HWND w, LPARAM lp) -> BOOL {
                auto* c = reinterpret_cast<TitleCtx*>(lp);
                DWORD pid = 0;
                GetWindowThreadProcessId(w, &pid);
                if (pid != c->pid) return TRUE;
                wchar_t buf[256] = {};
                GetWindowTextW(w, buf, 256);
                if (!c->target.empty() && wcscmp(buf, c->target.c_str()) == 0) {
                  c->found = w;
                  return FALSE;
                }
                return TRUE;
              },
              reinterpret_cast<LPARAM>(&ctx));
          if (ctx.found != nullptr) {
            ShowWindow(ctx.found, SW_RESTORE);
            SetForegroundWindow(ctx.found);
            result->Success(flutter::EncodableValue(true));
          } else {
            result->Success(flutter::EncodableValue(false));
          }
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (!start_minimized_ || is_popup_) {
      this->Show();
    } else {
      ShowWindow(GetHandle(), SW_HIDE);
    }
    if (is_popup_) {
      HWND h = GetHandle();
      int sw = GetSystemMetrics(SM_CXSCREEN);
      int sh = GetSystemMetrics(SM_CYSCREEN);
      ShowWindow(h, SW_RESTORE);
      SetWindowPos(h, HWND_TOPMOST, (sw - 560) / 2, (sh - 520) / 2, 560, 520,
                   SWP_SHOWWINDOW);
      SetWindowPos(h, HWND_NOTOPMOST, (sw - 560) / 2, (sh - 520) / 2, 560, 520,
                   SWP_SHOWWINDOW);
      SetForegroundWindow(h);
    }
  });

  // Add System Tray icon so closing (X) minimizes to tray (main window only).
  if (!is_popup_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = GetHandle();
    nid.uID = kTrayId;
    nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    nid.uCallbackMessage = kTrayIconMsg;
    nid.hIcon =
        LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
#ifdef _DEBUG
    wcscpy_s(nid.szTip, L"PakDM [DEBUG] - Pak Download Manager");
#elif defined(_PAKDM_PROFILE)
    wcscpy_s(nid.szTip, L"PakDM [PROFILE] - Pak Download Manager");
#else
    wcscpy_s(nid.szTip, L"PakDM - Pak Download Manager");
#endif
    Shell_NotifyIconW(NIM_ADD, &nid);
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (!is_popup_) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = GetHandle();
    nid.uID = kTrayId;
    Shell_NotifyIconW(NIM_DELETE, &nid);
  }

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_CLOSE:
      if (is_popup_) {
        DestroyWindow(hwnd);
      } else {
        ShowWindow(hwnd, SW_HIDE);
      }
      return 0;

    case kTrayIconMsg:
      if (lparam == WM_LBUTTONDBLCLK || lparam == WM_LBUTTONUP) {
        int sw = GetSystemMetrics(SM_CXSCREEN);
        int sh = GetSystemMetrics(SM_CYSCREEN);
        SetWindowPos(hwnd, HWND_TOP, (sw - 1120) / 2, (sh - 700) / 2, 1120, 700, SWP_SHOWWINDOW);
        ShowWindow(hwnd, SW_RESTORE);
        SetForegroundWindow(hwnd);
      } else if (lparam == WM_RBUTTONUP) {
        POINT pt;
        GetCursorPos(&pt);
        HMENU menu = CreatePopupMenu();
        AppendMenuW(menu, MF_STRING, kMenuOpen, L"Open PakDM");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, kMenuPauseAll, L"Pause All");
        AppendMenuW(menu, MF_STRING, kMenuResumeAll, L"Resume All");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, kMenuExit, L"Exit");
        SetForegroundWindow(hwnd);
        UINT cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY,
                                  pt.x, pt.y, 0, hwnd, nullptr);
        DestroyMenu(menu);
        if (cmd == kMenuOpen) {
          int sw = GetSystemMetrics(SM_CXSCREEN);
          int sh = GetSystemMetrics(SM_CYSCREEN);
          SetWindowPos(hwnd, HWND_TOP, (sw - 1120) / 2, (sh - 700) / 2, 1120, 700, SWP_SHOWWINDOW);
          ShowWindow(hwnd, SW_RESTORE);
          SetForegroundWindow(hwnd);
        } else if (cmd == kMenuPauseAll && window_channel_) {
          window_channel_->InvokeMethod("trayPauseAll", nullptr);
        } else if (cmd == kMenuResumeAll && window_channel_) {
          window_channel_->InvokeMethod("trayResumeAll", nullptr);
        } else if (cmd == kMenuExit) {
          DestroyWindow(hwnd);
        }
      }
      return 0;

    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
