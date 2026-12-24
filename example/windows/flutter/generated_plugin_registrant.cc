//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <url_launcher_windows/url_launcher_windows.h>
#include <webview_flutter_windows/webview_flutter_windows_plugin.h>

void RegisterPlugins(flutter::PluginRegistry* registry) {
  UrlLauncherWindowsRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("UrlLauncherWindows"));
  WebviewFlutterWindowsPluginRegisterWithRegistrar(
      registry->GetRegistrarForPlugin("WebviewFlutterWindowsPlugin"));
}
