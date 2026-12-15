// Starts Steam's real web helper with extra Chromium flags so its window
// draws correctly under Wine on macOS.
#include <windows.h>
#include <stdlib.h>
#include <wchar.h>

#define REAL_NAME L"steamwebhelper_real.exe"
#define EXTRA_FLAGS L"--disable-gpu --single-process"

/* Dombay recognises any version of this helper by this text. It must stay in
   the compiled file: it is referenced in main, so the optimiser keeps it.
   Never change it, or older helpers will no longer be recognised. */
static const volatile char dombay_marker[] = "DOMBAY-STEAMWEBHELPER-MARKER-1";

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, PWSTR args, int show)
{
    static wchar_t real[32768];
    DWORD n = GetModuleFileNameW(NULL, real, 32000);
    if (!n || n >= 32000) return 101;
    wchar_t *slash = wcsrchr(real, L'\\');
    if (!slash) return 102;
    /* Started under the name of the original: never start ourselves again. */
    if (_wcsicmp(slash + 1, REAL_NAME) == 0) return 106;
    if (dombay_marker[0] != 'D') return 107;   /* keeps the marker in the file */
    wcscpy(slash + 1, REAL_NAME);

    size_t cap = wcslen(real) + wcslen(EXTRA_FLAGS) + wcslen(args) + 8;
    wchar_t *cmd = calloc(cap, sizeof *cmd);
    if (!cmd) return 103;
    wcscpy(cmd, L"\"");
    wcscat(cmd, real);
    wcscat(cmd, L"\" " EXTRA_FLAGS L" ");
    wcscat(cmd, args);

    STARTUPINFOW si = { .cb = sizeof si };
    PROCESS_INFORMATION pi;
    if (!CreateProcessW(real, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi))
        return 104;
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 105;
    GetExitCodeProcess(pi.hProcess, &code);
    return (int)code;
}
