/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this file,
 * You can obtain one at https://mozilla.org/MPL/2.0/.
 */

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <wchar.h>
#include <stdint.h>

typedef struct {
    const wchar_t *exe;
    HWND window;
    unsigned long long area;
} WindowSearch;

static BOOL CALLBACK find_game_window(HWND window, LPARAM context)
{
    WindowSearch *search = (WindowSearch *)context;
    if (!IsWindowVisible(window)) return TRUE;

    DWORD process_id = 0;
    GetWindowThreadProcessId(window, &process_id);
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
    if (!process) return TRUE;

    wchar_t path[2048];
    DWORD length = ARRAYSIZE(path);
    BOOL found = QueryFullProcessImageNameW(process, 0, path, &length);
    CloseHandle(process);
    if (!found) return TRUE;

    const wchar_t *base = wcsrchr(path, L'\\');
    if (_wcsicmp(base ? base + 1 : path, search->exe) != 0) return TRUE;

    RECT client;
    if (!GetClientRect(window, &client)) return TRUE;
    LONG width = client.right - client.left;
    LONG height = client.bottom - client.top;
    if (width < 640 || height < 360) return TRUE;

    unsigned long long area = (unsigned long long)width * (unsigned long long)height;
    if (area > search->area) {
        search->area = area;
        search->window = window;
    }
    return TRUE;
}

static BOOL parse_size(const wchar_t *text, LONG *value)
{
    wchar_t *end = NULL;
    long parsed = wcstol(text, &end, 10);
    if (!text[0] || !end || *end || parsed < 1 || parsed > 32768) return FALSE;
    *value = (LONG)parsed;
    return TRUE;
}

static BOOL is_fullscreen_sized(HWND window)
{
    RECT bounds;
    if (!GetWindowRect(window, &bounds)) return FALSE;

    MONITORINFO monitor = {0};
    monitor.cbSize = sizeof(monitor);
    HMONITOR handle = MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST);
    if (!handle || !GetMonitorInfoW(handle, &monitor)) return FALSE;

    LONG width = bounds.right - bounds.left;
    LONG height = bounds.bottom - bounds.top;
    LONG screen_width = monitor.rcMonitor.right - monitor.rcMonitor.left;
    LONG screen_height = monitor.rcMonitor.bottom - monitor.rcMonitor.top;
    return width >= screen_width * 9 / 10 && height >= screen_height * 85 / 100;
}

static BOOL add_frame(HWND window, LONG desired_width, LONG desired_height)
{
    RECT current_client;
    if (!GetClientRect(window, &current_client)) return FALSE;
    LONG client_width = desired_width > 0 ? desired_width : current_client.right - current_client.left;
    LONG client_height = desired_height > 0 ? desired_height : current_client.bottom - current_client.top;

    LONG_PTR old_style = GetWindowLongPtrW(window, GWL_STYLE);
    const LONG_PTR chrome = WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX |
                            WS_MAXIMIZEBOX | WS_THICKFRAME;
    const LONG_PTR style = (old_style & ~(LONG_PTR)WS_POPUP) | chrome;
    RECT bounds = {0, 0, client_width, client_height};
    const DWORD ex_style = (DWORD)GetWindowLongPtrW(window, GWL_EXSTYLE);
    if (!AdjustWindowRectEx(&bounds, (DWORD)style, GetMenu(window) != NULL, ex_style)) return FALSE;

    SetLastError(ERROR_SUCCESS);
    if (!SetWindowLongPtrW(window, GWL_STYLE, style) && GetLastError() != ERROR_SUCCESS) return FALSE;

    LONG screen_width = GetSystemMetrics(SM_CXSCREEN);
    LONG screen_height = GetSystemMetrics(SM_CYSCREEN);
    LONG window_width = bounds.right - bounds.left;
    LONG window_height = bounds.bottom - bounds.top;
    LONG x = screen_width > window_width ? (screen_width - window_width) / 2 : 0;
    LONG y = screen_height > window_height ? (screen_height - window_height) / 2 : 0;
    const UINT flags = SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED;
    if (!SetWindowPos(window, NULL, x, y, window_width, window_height, flags)) {
        DWORD error = GetLastError();
        SetWindowLongPtrW(window, GWL_STYLE, old_style);
        SetLastError(error);
        return FALSE;
    }
    printf("Window frame set; game client remains %ld x %ld.\n", client_width, client_height);
    fflush(stdout);
    return TRUE;
}

int wmain(int argc, wchar_t **argv)
{
    if (argc != 2 && argc != 4) {
        fputs("Usage: window-frame.exe <target filename> [client width client height]\n", stderr);
        return 2;
    }

    LONG desired_width = 0;
    LONG desired_height = 0;
    if (argc == 4 && (!parse_size(argv[2], &desired_width) ||
                      !parse_size(argv[3], &desired_height))) {
        fputs("Client dimensions must be positive integers.\n", stderr);
        return 2;
    }

    BOOL reported_wait = FALSE;
    HWND configured_window = NULL;
    for (;;) {
        WindowSearch search = {argv[1], NULL, 0};
        EnumWindows(find_game_window, (LPARAM)&search);
        if (search.window) {
            BOOL fullscreen_sized = is_fullscreen_sized(search.window);
            if (fullscreen_sized && configured_window == search.window) {
                reported_wait = FALSE;
                Sleep(250);
                continue;
            }
            LONG_PTR style = GetWindowLongPtrW(search.window, GWL_STYLE);
            const LONG_PTR required = WS_CAPTION | WS_THICKFRAME;
            if ((style & required) != required || (style & (LONG_PTR)WS_POPUP)) {
                if (!add_frame(search.window, desired_width, desired_height)) {
                    fprintf(stderr, "Could not apply window controls (Win32 error %lu).\n", GetLastError());
                    fflush(stderr);
                } else {
                    configured_window = search.window;
                }
            } else if (fullscreen_sized) {
                configured_window = search.window;
            }
            reported_wait = FALSE;
        } else if (!reported_wait) {
            puts("Waiting for the Minecraft: Story Mode window.");
            fflush(stdout);
            reported_wait = TRUE;
        }
        Sleep(250);
    }
}
