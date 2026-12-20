#include "flutter_window.h"

#include <optional>
#include <shellapi.h>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {
constexpr UINT kTrayIconMsg = WM_APP + 101;
constexpr UINT kTrayId = 1;
constexpr UINT kMenuOpen = 1001;
constexpr UINT kMenuExit = 1002;
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project, bool is_popup)
    : project_(project), is_popup_(is_popup) {}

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

  auto channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "com.pakdm/window",
      &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        HWND hwnd = GetHandle();
        if (call.method_name() == "isHidden") {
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
        } else {
          result->NotImplemented();
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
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
    wcscpy_s(nid.szTip, L"Pak Download Manager");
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
        AppendMenuW(menu, MF_STRING, kMenuOpen, L"Open Pak Download Manager");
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
