#include "flutter_window.h"

#include <shlobj.h>
#include <winreg.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"

namespace {

// Windows 全局多媒体键（2026-12-16 晚）。
//
// 华硕 X550 这代把「Fn + 方向键」当多媒体控制键用：系统会把它们当标准媒体键
// （VK_MEDIA_*）上报。用 RegisterHotKey 在全局接住（App 不在前台也生效），
// 前台窗口收到的 WM_APPCOMMAND 也一并接（有的键盘 / 驱动只发这一路）。
// 四条命令与 Android 通知栏的 kCmd* 保持一致：toggle / next / previous / stop。
constexpr const char* kMusicHotkeyChannel = "com.lx.app/music_hotkeys";
constexpr int kMusicHotkeyBase = 0x4C40;  // 本窗口自己的四个 id，不撞别的程序
constexpr UINT kMusicHotkeyVks[4] = {
    VK_MEDIA_PLAY_PAUSE,
    VK_MEDIA_NEXT_TRACK,
    VK_MEDIA_PREV_TRACK,
    VK_MEDIA_STOP,
};
constexpr const char* kMusicHotkeyCommands[4] = {
    "toggle", "next", "previous", "stop",
};
constexpr const char* kMusicHotkeyNames[4] = {
    "playPause", "next", "previous", "stop",
};

// 系统 Known Folder 查询（2026-12-16 晚）。
//
// 为什么不让 Dart 拼 `%USERPROFILE%\Music`：用户可能在「属性 → 位置」里把
// 「音乐」重定向到别的盘，环境变量还停在 C:\Users\<name>。这里用
// SHGetKnownFolderPath(FOLDERID_Music) 拿系统真实位置，跟资源管理器一致。
constexpr const char* kPlatformPathsChannel = "com.lx.app/platform_paths";

std::wstring KnownFolderPath(REFKNOWNFOLDERID id) {
  PWSTR raw = nullptr;
  const HRESULT hr = SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, nullptr, &raw);
  if (FAILED(hr) || raw == nullptr) {
    if (raw) CoTaskMemFree(raw);
    return L"";
  }
  std::wstring path(raw);
  CoTaskMemFree(raw);
  return path;
}

std::string WideToUtf8(const std::wstring& w) {
  if (w.empty()) return std::string();
  const int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(),
                                    static_cast<int>(w.size()), nullptr, 0,
                                    nullptr, nullptr);
  if (n <= 0) return std::string();
  std::string out(static_cast<size_t>(n), '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()),
                      out.data(), n, nullptr, nullptr);
  return out;
}

std::wstring TrimWide(std::wstring value) {
  size_t begin = 0;
  while (begin < value.size() &&
         (value[begin] == L' ' || value[begin] == L'\t' ||
          value[begin] == L'\r' || value[begin] == L'\n')) {
    ++begin;
  }
  size_t end = value.size();
  while (end > begin &&
         (value[end - 1] == L' ' || value[end - 1] == L'\t' ||
          value[end - 1] == L'\r' || value[end - 1] == L'\n')) {
    --end;
  }
  return value.substr(begin, end - begin);
}

// #75：GBK（GB18030 超集）歌词兜底解码。Dart 没有 GBK 码表，又不引第三方包，
// 由 Windows 自带 API 解；非法字节返回空串（调用方当失败，不硬吐乱码）。
std::string DecodeGbkBytes(const std::vector<uint8_t>& bytes) {
  if (bytes.empty()) return std::string();
  const char* src = reinterpret_cast<const char*>(bytes.data());
  const int len = static_cast<int>(bytes.size());
  // 54936 = GB18030（覆盖 GBK）；937/936 兼容子集但不含扩展
  const UINT cp = 54936;
  const int wide_len =
      ::MultiByteToWideChar(cp, MB_ERR_INVALID_CHARS, src, len, nullptr, 0);
  if (wide_len <= 0) return std::string();
  std::wstring wide(static_cast<size_t>(wide_len), L'\0');
  const int written = ::MultiByteToWideChar(
      cp, MB_ERR_INVALID_CHARS, src, len, wide.data(), wide_len);
  if (written <= 0) return std::string();
  wide.resize(static_cast<size_t>(written));
  return WideToUtf8(wide);
}

std::wstring LowerWide(std::wstring value) {
  for (auto& ch : value) {
    if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
  }
  return value;
}

// 读取 Windows 当前用户系统代理（只读，不改 Internet Settings）。
//
// 给 App 内「检查更新 / 下载更新包」用（2026-12-20 选项 A）：只有 GitHub 域名会
// 用它，业务中继 / 本机服务保持 DIRECT。ProxyEnable=0 或只有 PAC / SOCKS 时返回
// 空串，由 Dart 按直连处理；ProxyServer 可能是 "host:port" 或
// "http=host:port;https=host:port;socks=..."，优先拿 https（更新全是 https）。
std::string ReadSystemHttpProxy() {
  HKEY key = nullptr;
  const wchar_t* kInternetSettings =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings";
  if (::RegOpenKeyExW(HKEY_CURRENT_USER, kInternetSettings, 0, KEY_QUERY_VALUE, &key) !=
      ERROR_SUCCESS) {
    return std::string();
  }
  DWORD enabled = 0;
  DWORD enabled_size = sizeof(enabled);
  DWORD enabled_type = 0;
  const LONG enable_r = ::RegQueryValueExW(
      key, L"ProxyEnable", nullptr, &enabled_type,
      reinterpret_cast<LPBYTE>(&enabled), &enabled_size);
  if (enable_r != ERROR_SUCCESS || enabled_type != REG_DWORD || enabled == 0) {
    ::RegCloseKey(key);
    return std::string();
  }

  DWORD type = 0;
  DWORD bytes = 0;
  const LONG size_r = ::RegQueryValueExW(key, L"ProxyServer", nullptr, &type, nullptr, &bytes);
  if (size_r != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ) ||
      bytes < sizeof(wchar_t)) {
    ::RegCloseKey(key);
    return std::string();
  }
  std::wstring raw(bytes / sizeof(wchar_t), L'\0');
  DWORD read_bytes = bytes;
  const LONG read_r = ::RegQueryValueExW(
      key, L"ProxyServer", nullptr, &type,
      reinterpret_cast<LPBYTE>(raw.data()), &read_bytes);
  ::RegCloseKey(key);
  if (read_r != ERROR_SUCCESS) return std::string();
  while (!raw.empty() && raw.back() == L'\0') raw.pop_back();
  raw = TrimWide(raw);
  if (raw.empty()) return std::string();

  std::wstring chosen;
  if (raw.find(L'=') != std::wstring::npos) {
    std::wstring http_val;
    std::wstring https_val;
    std::wstring first_val;
    size_t start = 0;
    while (start <= raw.size()) {
      const size_t semi = raw.find(L';', start);
      std::wstring part = raw.substr(
          start, semi == std::wstring::npos ? std::wstring::npos : semi - start);
      const size_t eq = part.find(L'=');
      if (eq != std::wstring::npos) {
        const std::wstring name = LowerWide(TrimWide(part.substr(0, eq)));
        const std::wstring val = TrimWide(part.substr(eq + 1));
        if (!val.empty() && first_val.empty()) first_val = val;
        if (name == L"https") https_val = val;
        else if (name == L"http") http_val = val;
      } else {
        const std::wstring val = TrimWide(part);
        if (!val.empty() && first_val.empty()) first_val = val;
      }
      if (semi == std::wstring::npos) break;
      start = semi + 1;
    }
    chosen = !https_val.empty() ? https_val : (!http_val.empty() ? http_val : first_val);
  } else {
    chosen = raw;
  }
  if (chosen.empty()) return std::string();
  const std::wstring head = LowerWide(chosen);
  if (head.rfind(L"http://", 0) == 0) {
    chosen = chosen.substr(7);
  } else if (head.rfind(L"https://", 0) == 0) {
    chosen = chosen.substr(8);
  } else if (head.rfind(L"socks", 0) == 0) {
    // Dart HttpClient 的 PROXY 只接 HTTP CONNECT 代理，SOCKS 不能直接喂
    return std::string();
  }
  return WideToUtf8(TrimWide(chosen));
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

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

  // 音乐全局快捷键通道：原生 → Dart 发 onMusicCommand；Dart 可用 getStatus
  // 看四个键的注册结果（排查「按了没反应」时先看这个）。
  music_hotkey_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kMusicHotkeyChannel,
          &flutter::StandardMethodCodec::GetInstance());
  music_hotkey_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "getStatus") {
          flutter::EncodableMap status;
          for (int i = 0; i < 4; ++i) {
            status[flutter::EncodableValue(kMusicHotkeyNames[i])] =
                flutter::EncodableValue(music_hotkeys_registered_[i]);
          }
          result->Success(flutter::EncodableValue(status));
        } else {
          result->NotImplemented();
        }
      });
  RegisterMusicHotkeys();

  // 给 Dart 查系统「音乐」目录（下载目录 = 它下面的 LxAI）。
  platform_paths_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kPlatformPathsChannel,
          &flutter::StandardMethodCodec::GetInstance());
  platform_paths_channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "getMusicDirectory") {
          const std::wstring dir = KnownFolderPath(FOLDERID_Music);
          if (dir.empty()) {
            result->Error("KNOWN_FOLDER_FAILED", "拿不到系统「音乐」目录");
          } else {
            result->Success(flutter::EncodableValue(WideToUtf8(dir)));
          }
        } else if (call.method_name() == "getSystemHttpProxy") {
          // 只给 App 内更新用（2026-12-20 选项 A），没开代理返回空串。
          result->Success(flutter::EncodableValue(ReadSystemHttpProxy()));
        } else if (call.method_name() == "decodeGbkBytes") {
          // #75：歌词 GBK/GB18030 兜底解码；参数 {bytes: Uint8List}，失败回 null。
          std::string decoded;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            const auto it = args->find(flutter::EncodableValue("bytes"));
            if (it != args->end()) {
              const auto* bytes = std::get_if<std::vector<uint8_t>>(&it->second);
              if (bytes != nullptr) decoded = DecodeGbkBytes(*bytes);
            }
          }
          if (decoded.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(decoded));
          }
        } else {
          result->NotImplemented();
        }
      });

  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  UnregisterMusicHotkeys();
  music_hotkey_channel_ = nullptr;
  platform_paths_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RegisterMusicHotkeys() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  for (int i = 0; i < 4; ++i) {
    music_hotkeys_registered_[i] =
        ::RegisterHotKey(hwnd, kMusicHotkeyBase + i, MOD_NOREPEAT,
                         kMusicHotkeyVks[i]) != 0;
  }
}

void FlutterWindow::UnregisterMusicHotkeys() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  for (int i = 0; i < 4; ++i) {
    if (music_hotkeys_registered_[i]) {
      ::UnregisterHotKey(hwnd, kMusicHotkeyBase + i);
      music_hotkeys_registered_[i] = false;
    }
  }
}

void FlutterWindow::SendMusicHotkeyCommand(int index) {
  if (index < 0 || index >= 4 || !music_hotkey_channel_) return;
  // 同一次按键可能先后走 WM_HOTKEY 和 WM_APPCOMMAND 两路；120ms 内只认一次，
  // 否则「播放/暂停」等于连按两下，界面看着像没反应。
  const ULONGLONG now = ::GetTickCount64();
  if (now - music_hotkey_last_[index] < 120) return;
  music_hotkey_last_[index] = now;
  music_hotkey_channel_->InvokeMethod(
      "onMusicCommand",
      std::make_unique<flutter::EncodableValue>(
          std::string(kMusicHotkeyCommands[index])));
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // 必须在 Flutter 分发之前接住：前台时媒体键可能被它当成普通按键吞掉。
  if (message == WM_HOTKEY) {
    const int id = static_cast<int>(wparam);
    if (id >= kMusicHotkeyBase && id < kMusicHotkeyBase + 4) {
      SendMusicHotkeyCommand(id - kMusicHotkeyBase);
      return 0;
    }
  } else if (message == WM_APPCOMMAND) {
    // WM_APPCOMMAND 的 lParam 高 12 位是 APPCOMMAND 代码（函数宏不在各 SDK
    // 版本里都稳定，直接按位取，值见 WinUser.h）。
    const int app_command = static_cast<int>((lparam >> 16) & 0x0FFF);
    int index = -1;
    if (app_command == 14 /*APPCOMMAND_MEDIA_PLAY_PAUSE*/) {
      index = 0;
    } else if (app_command == 11 /*APPCOMMAND_MEDIA_NEXTTRACK*/) {
      index = 1;
    } else if (app_command == 12 /*APPCOMMAND_MEDIA_PREVIOUSTRACK*/) {
      index = 2;
    } else if (app_command == 13 /*APPCOMMAND_MEDIA_STOP*/) {
      index = 3;
    }
    if (index >= 0) {
      SendMusicHotkeyCommand(index);
      return TRUE;
    }
    if (app_command == 46 /*APPCOMMAND_MEDIA_PLAY*/ ||
        app_command == 47 /*APPCOMMAND_MEDIA_PAUSE*/) {
      if (music_hotkey_channel_) {
        music_hotkey_channel_->InvokeMethod(
            "onMusicCommand",
            std::make_unique<flutter::EncodableValue>(
                std::string(app_command == 46 ? "play" : "pause")));
      }
      return TRUE;
    }
  }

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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
