#include <windows.h>

#include <shellapi.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <cstdlib>
#include <filesystem>
#include <string>

namespace {

bool RecycleFile(const std::wstring& path) {
  using Microsoft::WRL::ComPtr;
  const DWORD attributes = GetFileAttributesW(path.c_str());
  if (attributes == INVALID_FILE_ATTRIBUTES ||
      (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) {
    return false;
  }

  ComPtr<IFileOperation> operation;
  ComPtr<IShellItem> item;
  if (FAILED(CoCreateInstance(CLSID_FileOperation, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(operation.GetAddressOf()))) ||
      FAILED(SHCreateItemFromParsingName(path.c_str(), nullptr,
                                         IID_PPV_ARGS(item.GetAddressOf()))) ||
      FAILED(operation->SetOperationFlags(FOFX_RECYCLEONDELETE | FOF_SILENT |
                                          FOF_NOERRORUI | FOFX_EARLYFAILURE)) ||
      FAILED(operation->DeleteItem(item.Get(), nullptr)) ||
      FAILED(operation->PerformOperations())) {
    return false;
  }
  BOOL aborted = FALSE;
  return SUCCEEDED(operation->GetAnyOperationsAborted(&aborted)) && !aborted &&
         GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES &&
         GetLastError() == ERROR_FILE_NOT_FOUND;
}

}  // namespace

int APIENTRY wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
  int count = 0;
  wchar_t** arguments = CommandLineToArgvW(GetCommandLineW(), &count);
  if (arguments == nullptr) {
    return EXIT_FAILURE;
  }
  const std::wstring path = count == 2 ? arguments[1] : L"";
  LocalFree(arguments);
  if (!std::filesystem::path(path).is_absolute() ||
      FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
    return EXIT_FAILURE;
  }
  const bool recycled = RecycleFile(path);
  CoUninitialize();
  return recycled ? EXIT_SUCCESS : EXIT_FAILURE;
}
