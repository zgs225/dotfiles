/* LD_PRELOAD shim for DingTalk's bundled Qt 5.15.
 *
 * DingTalk calls QApplication::setStyleSheet("QWidget {color:black;} ") once
 * at startup.  Its bundled Qt has no platform theme, so the resulting
 * QFileDialog is a mixed light/dark mess with black text on dark chrome.
 *
 * This shim intercepts only that one call (QString length == 23) and swaps in
 * the dark QFileDialog stylesheet from ~/.config/dingtalk-qtfix.qss (with an
 * embedded fallback), plus sets the icon theme to Papirus-Dark.  Every other
 * call and all failure paths pass through untouched.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Fallback stylesheet, kept in sync with ~/.config/dingtalk-qtfix.qss. */
static const char *const FALLBACK_QSS =
    "/* DingTalk Qt stylesheet fix.\n"
    " * Keeps DingTalk's intended black text for non-dialog widgets, then themes\n"
    " * QFileDialog (and only QFileDialog) in a dark glass palette.\n"
    " */\n"
    "QWidget { color: black; }\n"
    "\n"
    "QFileDialog,\n"
    "QFileDialog QWidget {\n"
    "    background-color: #131619;\n"
    "    color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QLabel {\n"
    "    background: transparent;\n"
    "    color: #eae8e1;\n"
    "    padding: 1px 2px;\n"
    "}\n"
    "\n"
    "QFileDialog QTreeView,\n"
    "QFileDialog QListView {\n"
    "    background-color: #1b2126;\n"
    "    alternate-background-color: #1e2429;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "    outline: 0;\n"
    "    selection-background-color: #2a4a47;\n"
    "    selection-color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QTreeView::item {\n"
    "    color: #eae8e1;\n"
    "    padding: 5px 6px;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QListView::item {\n"
    "    color: #eae8e1;\n"
    "    padding: 4px 0px;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QTreeView::item:hover,\n"
    "QFileDialog QListView::item:hover {\n"
    "    background-color: #222a2f;\n"
    "    color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QTreeView::item:selected,\n"
    "QFileDialog QListView::item:selected {\n"
    "    background-color: #2a4a47;\n"
    "    color: #b8dcd4;\n"
    "}\n"
    "\n"
    "QFileDialog QTreeView::branch {\n"
    "    background: transparent;\n"
    "}\n"
    "\n"
    "QFileDialog QHeaderView {\n"
    "    background-color: #1b2126;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QHeaderView::section {\n"
    "    background-color: #1e2429;\n"
    "    color: #a9b3b4;\n"
    "    padding: 5px 8px;\n"
    "    border: 0;\n"
    "    border-right: 1px solid #2a3238;\n"
    "    border-bottom: 1px solid #2a3238;\n"
    "}\n"
    "\n"
    "QFileDialog QHeaderView::section:hover {\n"
    "    background-color: #232b30;\n"
    "    color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QLineEdit {\n"
    "    background-color: #131619;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "    padding: 5px 7px;\n"
    "    selection-background-color: #2a4a47;\n"
    "    selection-color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QLineEdit:hover {\n"
    "    border-color: #3a454b;\n"
    "}\n"
    "\n"
    "QFileDialog QLineEdit:focus {\n"
    "    border-color: #9ec8c0;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox {\n"
    "    background-color: #1b2126;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "    padding: 5px 8px;\n"
    "    selection-background-color: #2a4a47;\n"
    "    selection-color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox:hover {\n"
    "    background-color: #1e2429;\n"
    "    border-color: #3a454b;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox:focus,\n"
    "QFileDialog QComboBox:on {\n"
    "    border-color: #9ec8c0;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox::drop-down {\n"
    "    subcontrol-origin: padding;\n"
    "    subcontrol-position: top right;\n"
    "    width: 22px;\n"
    "    border: 0;\n"
    "    border-left: 1px solid #2a3238;\n"
    "    border-top-right-radius: 4px;\n"
    "    border-bottom-right-radius: 4px;\n"
    "    background-color: #1e2429;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox::down-arrow {\n"
    "    image: url(/usr/share/icons/Papirus-Dark/16x16/actions/pan-down.svg);\n"
    "    width: 12px;\n"
    "    height: 12px;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox QFrame {\n"
    "    background-color: #1b2126;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox QAbstractItemView {\n"
    "    background-color: #1b2126;\n"
    "    alternate-background-color: #1e2429;\n"
    "    color: #eae8e1;\n"
    "    border: 0;\n"
    "    outline: 0;\n"
    "    selection-background-color: #2a4a47;\n"
    "    selection-color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox QAbstractItemView::item {\n"
    "    color: #eae8e1;\n"
    "    padding: 5px 7px;\n"
    "}\n"
    "\n"
    "QFileDialog QComboBox QAbstractItemView::item:hover,\n"
    "QFileDialog QComboBox QAbstractItemView::item:selected {\n"
    "    background-color: #2a4a47;\n"
    "    color: #b8dcd4;\n"
    "}\n"
    "\n"
    "QFileDialog QToolButton {\n"
    "    background-color: #1e2429;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "    padding: 4px;\n"
    "}\n"
    "\n"
    "QFileDialog QToolButton:hover {\n"
    "    background-color: #232b30;\n"
    "    border-color: #3a454b;\n"
    "}\n"
    "\n"
    "QFileDialog QToolButton:pressed,\n"
    "QFileDialog QToolButton:on {\n"
    "    background-color: #2a4a47;\n"
    "    border-color: #9ec8c0;\n"
    "}\n"
    "\n"
    "QFileDialog QToolButton:disabled {\n"
    "    background-color: #171b1f;\n"
    "    color: #6b7478;\n"
    "    border-color: #1e2429;\n"
    "}\n"
    "\n"
    "/* QFileDialog fills its toolbar buttons with QStyle standard icons (Fusion's\n"
    " * green arrows), which ignore QIcon::setThemeName.  Point them at Papirus-Dark\n"
    " * explicitly; objectNames are stable in Qt 5.15's QFileDialog. */\n"
    "QFileDialog QToolButton#backButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/go-previous.svg);\n"
    "}\n"
    "QFileDialog QToolButton#forwardButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/go-next.svg);\n"
    "}\n"
    "QFileDialog QToolButton#toParentButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/go-up.svg);\n"
    "}\n"
    "QFileDialog QToolButton#newFolderButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/folder-new.svg);\n"
    "}\n"
    "QFileDialog QToolButton#listModeButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/view-grid.svg);\n"
    "}\n"
    "QFileDialog QToolButton#detailModeButton {\n"
    "    qproperty-icon: url(/usr/share/icons/Papirus-Dark/16x16/actions/view-list-details.svg);\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton {\n"
    "    background-color: #1e2429;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    border-radius: 4px;\n"
    "    padding: 5px 14px;\n"
    "    min-width: 72px;\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton:hover {\n"
    "    background-color: #232b30;\n"
    "    border-color: #3a454b;\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton:pressed {\n"
    "    background-color: #2a4a47;\n"
    "    border-color: #9ec8c0;\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton:default {\n"
    "    background-color: #203130;\n"
    "    border-color: #9ec8c0;\n"
    "    color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton:default:hover {\n"
    "    background-color: #2a4a47;\n"
    "}\n"
    "\n"
    "QFileDialog QPushButton:disabled {\n"
    "    background-color: #171b1f;\n"
    "    color: #6b7478;\n"
    "    border-color: #1e2429;\n"
    "}\n"
    "\n"
    "QFileDialog QDialogButtonBox {\n"
    "    background: transparent;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar:vertical {\n"
    "    background: #131619;\n"
    "    width: 12px;\n"
    "    margin: 0;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::handle:vertical {\n"
    "    background: #354046;\n"
    "    min-height: 24px;\n"
    "    border-radius: 4px;\n"
    "    margin: 2px;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::handle:vertical:hover {\n"
    "    background: #46545c;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar:horizontal {\n"
    "    background: #131619;\n"
    "    height: 12px;\n"
    "    margin: 0;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::handle:horizontal {\n"
    "    background: #354046;\n"
    "    min-width: 24px;\n"
    "    border-radius: 4px;\n"
    "    margin: 2px;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::handle:horizontal:hover {\n"
    "    background: #46545c;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::add-line:vertical,\n"
    "QFileDialog QScrollBar::sub-line:vertical {\n"
    "    background: none;\n"
    "    border: none;\n"
    "    height: 0px;\n"
    "    width: 0px;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::add-line:horizontal,\n"
    "QFileDialog QScrollBar::sub-line:horizontal {\n"
    "    background: none;\n"
    "    border: none;\n"
    "    height: 0px;\n"
    "    width: 0px;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::up-arrow:vertical,\n"
    "QFileDialog QScrollBar::down-arrow:vertical,\n"
    "QFileDialog QScrollBar::left-arrow:horizontal,\n"
    "QFileDialog QScrollBar::right-arrow:horizontal {\n"
    "    background: none;\n"
    "    border: none;\n"
    "    width: 0px;\n"
    "    height: 0px;\n"
    "    image: none;\n"
    "}\n"
    "\n"
    "QFileDialog QScrollBar::add-page:vertical,\n"
    "QFileDialog QScrollBar::sub-page:vertical,\n"
    "QFileDialog QScrollBar::add-page:horizontal,\n"
    "QFileDialog QScrollBar::sub-page:horizontal {\n"
    "    background: none;\n"
    "}\n"
    "\n"
    "QFileDialog QAbstractScrollArea::corner {\n"
    "    background-color: #131619;\n"
    "    border: 0;\n"
    "}\n"
    "\n"
    "QFileDialog QSplitter::handle {\n"
    "    background-color: #2a3238;\n"
    "    width: 3px;\n"
    "    height: 3px;\n"
    "}\n"
    "\n"
    "QFileDialog QMenu {\n"
    "    background-color: #1b2126;\n"
    "    color: #eae8e1;\n"
    "    border: 1px solid #2a3238;\n"
    "    padding: 4px;\n"
    "}\n"
    "\n"
    "QFileDialog QMenu::item {\n"
    "    background: transparent;\n"
    "    color: #eae8e1;\n"
    "    padding: 5px 18px;\n"
    "}\n"
    "\n"
    "QFileDialog QMenu::item:selected {\n"
    "    background-color: #2a4a47;\n"
    "    color: #eae8e1;\n"
    "}\n"
    "\n"
    "QFileDialog QMenu::item:disabled {\n"
    "    color: #6b7478;\n"
    "}\n"
    "\n"
    "QFileDialog QMenu::separator {\n"
    "    height: 1px;\n"
    "    background: #2a3238;\n"
    "    margin: 4px 6px;\n"
    "}"
    ;

typedef void (*setStyleSheet_fn)(void *app, const void *qstring);
typedef void (*widgetSetStyleSheet_fn)(void *widget, const void *qstring);
typedef void (*widgetStyleSheetGetter_fn)(void *ret, void *widget);
typedef void (*qstring_append_fn)(void *self, const void *other);
typedef void (*qstring_assign_fn)(void *self, const void *other);
typedef void (*fromUtf8_helper_fn)(void *ret, const char *str, int size);
typedef void (*setThemeName_fn)(const void *qstring);

/* DingTalk's Qt libraries are loaded into a local dlopen() scope, so neither
 * RTLD_NEXT nor RTLD_DEFAULT can see them from an LD_PRELOAD object.  Locate
 * the already-loaded libQt5Widgets.so.5 and resolve through its handle. */
struct phdr_scan {
    const char *needle;
    char path[4096];
};

static int phdr_find_cb(struct dl_phdr_info *info, size_t size, void *data)
{
    struct phdr_scan *scan = (struct phdr_scan *)data;
    (void)size;
    if (!scan->path[0] && info->dlpi_name && *info->dlpi_name
        && strstr(info->dlpi_name, scan->needle)) {
        strncpy(scan->path, info->dlpi_name, sizeof(scan->path) - 1);
        scan->path[sizeof(scan->path) - 1] = '\0';
        return 1;
    }
    return 0;
}

static void *open_qt_widgets_handle(void)
{
    void *h = dlopen("libQt5Widgets.so.5", RTLD_NOLOAD | RTLD_LAZY);
    if (h)
        return h;

    struct phdr_scan scan;
    memset(&scan, 0, sizeof(scan));
    scan.needle = "libQt5Widgets.so";
    dl_iterate_phdr(phdr_find_cb, &scan);
    if (!scan.path[0])
        return NULL;
    return dlopen(scan.path, RTLD_NOLOAD | RTLD_LAZY);
}

static char g_qss_buf[512 * 1024];
static char g_dialog_qss_buf[512 * 1024];

static void log_line(const char *fmt, ...)
{
    const char *home = getenv("HOME");
    if (!home || !*home)
        return;

    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/.cache/dingtalk-qtfix.log", home);
    if (n <= 0 || (size_t)n >= sizeof(path))
        return;

    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0)
        return;

    char line[4096];
    time_t now = time(NULL);
    struct tm tm_now;
    char ts[64] = "?";
    if (gmtime_r(&now, &tm_now))
        strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%SZ", &tm_now);

    int off = snprintf(line, sizeof(line), "%s dingtalk-qtfix: ", ts);
    if (off < 0)
        off = 0;
    va_list ap;
    va_start(ap, fmt);
    int m = vsnprintf(line + (size_t)off, sizeof(line) - (size_t)off, fmt, ap);
    va_end(ap);
    if (m < 0)
        m = 0;
    size_t len = (size_t)off + (size_t)m;
    if (len > sizeof(line) - 2)
        len = sizeof(line) - 2;
    line[len++] = '\n';
    ssize_t ignored = write(fd, line, len);
    (void)ignored;
    close(fd);
}

/* Read ~/.config/dingtalk-qtfix.qss into g_qss_buf; returns length or -1. */
static int load_qss_file(void)
{
    const char *home = getenv("HOME");
    if (!home || !*home)
        return -1;

    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/.config/dingtalk-qtfix.qss", home);
    if (n <= 0 || (size_t)n >= sizeof(path))
        return -1;

    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;

    size_t total = 0;
    while (total < sizeof(g_qss_buf) - 1) {
        ssize_t r = read(fd, g_qss_buf + total, sizeof(g_qss_buf) - 1 - total);
        if (r < 0) {
            if (errno == EINTR)
                continue;
            close(fd);
            return -1;
        }
        if (r == 0)
            break;
        total += (size_t)r;
    }
    close(fd);
    if (total == 0)
        return -1;
    g_qss_buf[total] = '\0';
    return (int)total;
}

/* Load only the QFileDialog-scoped part of the stylesheet (starting at the
 * "QFileDialog," selector).  This is appended to DingTalk's widget-level
 * stylesheets so its dialog rules win over DingTalk's light parent rules. */
static int load_dialog_qss_slice(char *dst, size_t dstsz)
{
    static const char marker[] = "\nQFileDialog,\n";
    const char *src = FALLBACK_QSS;
    int n = load_qss_file();
    const char *p = NULL;
    if (n > 0)
        p = strstr(g_qss_buf, marker);
    if (!p)
        p = strstr(FALLBACK_QSS, marker);
    if (p)
        src = p + 1;

    size_t len = strlen(src);
    if (len >= dstsz)
        len = dstsz - 1;
    memcpy(dst, src, len);
    dst[len] = '\0';
    return (int)len;
}

__attribute__((visibility("default")))
void _ZN12QApplication13setStyleSheetERK7QString(void *app, const void *qstring)
{
    static setStyleSheet_fn real_fn;
    static fromUtf8_helper_fn from_utf8;
    static setThemeName_fn set_theme;
    static int resolving;
    static __thread int in_hook;

    if (in_hook) {
        if (real_fn)
            real_fn(app, qstring);
        return;
    }
    in_hook = 1;

    if (!real_fn && !resolving) {
        resolving = 1;
        void *qt = open_qt_widgets_handle();
        void *self = (void *)&_ZN12QApplication13setStyleSheetERK7QString;
        void *real = dlsym(RTLD_NEXT,
            "_ZN12QApplication13setStyleSheetERK7QString");
        if (real == self)
            real = NULL;
        if (!real && qt) {
            real = dlsym(qt, "_ZN12QApplication13setStyleSheetERK7QString");
            if (!real)
                real = dlvsym(qt, "_ZN12QApplication13setStyleSheetERK7QString",
                              "Qt_5");
        }
        if (!real) {
            real = dlsym(RTLD_DEFAULT,
                "_ZN12QApplication13setStyleSheetERK7QString");
            if (real == self)
                real = NULL;
        }
        real_fn = (setStyleSheet_fn)real;
        from_utf8 = (fromUtf8_helper_fn)dlsym(RTLD_DEFAULT,
            "_ZN7QString15fromUtf8_helperEPKci");
        if (!from_utf8 && qt)
            from_utf8 = (fromUtf8_helper_fn)dlsym(qt,
                "_ZN7QString15fromUtf8_helperEPKci");
        set_theme = (setThemeName_fn)dlsym(RTLD_DEFAULT,
            "_ZN5QIcon12setThemeNameERK7QString");
        if (!set_theme && qt)
            set_theme = (setThemeName_fn)dlsym(qt,
                "_ZN5QIcon12setThemeNameERK7QString");
        resolving = 0;
    }

    if (!real_fn) {
        log_line("hooked but real setStyleSheet symbol unresolved; skipped");
        in_hook = 0;
        return;
    }
    if (!qstring) {
        real_fn(app, qstring);
        in_hook = 0;
        return;
    }

    /* QString::size() is inline in Qt 5.15 (no exported symbol); the QString
     * object is one QArrayData* and QArrayData::size lives at offset 4.
     * (QApplication::setStyleSheet itself reads it exactly this way.) */
    const void *data = *(const void *const *)qstring;
    int len = data ? *(const int *)((const char *)data + 4) : -1;

    /* DingTalk's exact startup stylesheet: "QWidget {color:black;} " = 23 B. */
    if (len == 23 && from_utf8) {
        int qss_len = load_qss_file();
        const char *qss_src = "file";
        if (qss_len < 0) {
            strncpy(g_qss_buf, FALLBACK_QSS, sizeof(g_qss_buf) - 1);
            g_qss_buf[sizeof(g_qss_buf) - 1] = '\0';
            qss_len = (int)strlen(g_qss_buf);
            qss_src = "fallback";
        }

        /* Both QString temporaries are intentionally left allocated: the
         * stylesheet is set once per process and QIcon theme is process-wide,
         * so leaking a few dozen bytes avoids touching inline Qt destructors. */
        unsigned long long qss_storage = 0;
        from_utf8(&qss_storage, g_qss_buf, qss_len);

        int theme_ok = 0;
        if (set_theme) {
            static const char theme_name[] = "Papirus-Dark";
            unsigned long long theme_storage = 0;
            from_utf8(&theme_storage, theme_name, (int)sizeof(theme_name) - 1);
            set_theme(&theme_storage);
            theme_ok = 1;
        }

        real_fn(app, &qss_storage);

        log_line("intercepted len=%d replaced=1 qss_bytes=%d qss_source=%s "
                 "setStyleSheet=ok fromUtf8=ok setThemeName=%s",
                 len, qss_len, qss_src, theme_ok ? "ok(Papirus-Dark)" : "missing");
        in_hook = 0;
        return;
    }

    if (len == 23) {
        log_line("intercepted len=%d replaced=0 (fromUtf8 symbol missing)",
                 len);
    }

    real_fn(app, qstring);
    in_hook = 0;
}

/* ---- QFileDialog static convenience function hooks ----------------------
 * DingTalk installs widget-level style sheets on its native chat input
 * parent widget.  Qt inherits widget style sheets into the top-level
 * QFileDialog and gives them precedence over the application style sheet,
 * which turned the dialog's QTreeView/QListView/QComboBox back to light
 * defaults.  The assembly stubs (dingtalk-qtfix-stubs.S) wrap the four
 * QFileDialog::get* functions DingTalk imports; around each modal dialog we
 * temporarily append the QFileDialog-scoped rules to the parent widget's own
 * style sheet (so they outrank its existing rules by specificity), then
 * restore the original style sheet when the dialog closes.
 */
__attribute__((visibility("hidden"))) void *qtfix_real_getOpenFileName;
__attribute__((visibility("hidden"))) void *qtfix_real_getOpenFileNames;
__attribute__((visibility("hidden"))) void *qtfix_real_getSaveFileName;
__attribute__((visibility("hidden"))) void *qtfix_real_getExistingDirectory;

static widgetSetStyleSheet_fn qwidget_setStyleSheet;
static widgetStyleSheetGetter_fn qwidget_styleSheet;
static qstring_append_fn w_append;
static qstring_assign_fn w_assign;
static fromUtf8_helper_fn w_from_utf8;
static int w_resolved;
static int w_resolving;
static int dialog_qss_ready;
static unsigned long long dialog_qss_storage;
static unsigned long long empty_qstorage;

static void *sym_on_handle(void *qt, const char *name)
{
    void *p = dlsym(qt, name);
    if (!p)
        p = dlvsym(qt, name, "Qt_5");
    return p;
}

static void resolve_widget_syms(void)
{
    if (w_resolved || w_resolving)
        return;
    w_resolving = 1;
    void *qt = open_qt_widgets_handle();
    if (qt) {
        qwidget_setStyleSheet = (widgetSetStyleSheet_fn)sym_on_handle(qt,
            "_ZN7QWidget13setStyleSheetERK7QString");
        qwidget_styleSheet = (widgetStyleSheetGetter_fn)sym_on_handle(qt,
            "_ZNK7QWidget10styleSheetEv");
        w_append = (qstring_append_fn)sym_on_handle(qt,
            "_ZN7QString6appendERKS_");
        w_assign = (qstring_assign_fn)sym_on_handle(qt,
            "_ZN7QStringaSERKS_");
        w_from_utf8 = (fromUtf8_helper_fn)sym_on_handle(qt,
            "_ZN7QString15fromUtf8_helperEPKci");
        qtfix_real_getOpenFileName = sym_on_handle(qt,
            "_ZN11QFileDialog15getOpenFileNameEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE");
        qtfix_real_getOpenFileNames = sym_on_handle(qt,
            "_ZN11QFileDialog16getOpenFileNamesEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE");
        qtfix_real_getSaveFileName = sym_on_handle(qt,
            "_ZN11QFileDialog15getSaveFileNameEP7QWidgetRK7QStringS4_S4_PS2_6QFlagsINS_6OptionEE");
        qtfix_real_getExistingDirectory = sym_on_handle(qt,
            "_ZN11QFileDialog20getExistingDirectoryEP7QWidgetRK7QStringS4_6QFlagsINS_6OptionEE");
    }
    w_resolving = 0;
    w_resolved = 1;
}

struct restore_token {
    void *widget;
    unsigned long long orig;
};
static struct restore_token token_pool[8];
static int token_depth;

__attribute__((visibility("hidden")))
void *qtfix_dialog_prepare(void *parent)
{
    if (!w_resolved && !w_resolving)
        resolve_widget_syms();
    if (!parent || !qwidget_setStyleSheet || !qwidget_styleSheet
        || !w_from_utf8 || !w_append)
        return NULL;
    if (token_depth >= (int)(sizeof(token_pool) / sizeof(token_pool[0])))
        return NULL;

    if (!dialog_qss_ready) {
        int dl = load_dialog_qss_slice(g_dialog_qss_buf,
                                       sizeof(g_dialog_qss_buf));
        w_from_utf8(&dialog_qss_storage, g_dialog_qss_buf, dl);
        w_from_utf8(&empty_qstorage, "", 0);
        dialog_qss_ready = 1;
    }

    struct restore_token *tok = &token_pool[token_depth];
    unsigned long long orig = 0;
    qwidget_styleSheet(&orig, parent);
    const void *data = NULL;
    memcpy(&data, &orig, sizeof(data));
    int len = data ? *(const int *)((const char *)data + 4) : -1;

    unsigned long long combined = 0;
    w_from_utf8(&combined, "", 0);
    if (len > 0)
        w_append(&combined, &orig);
    w_append(&combined, &dialog_qss_storage);
    qwidget_setStyleSheet(parent, &combined);
    if (w_assign)
        w_assign(&combined, &empty_qstorage);

    tok->widget = parent;
    tok->orig = orig;
    token_depth++;
    log_line("dialog open: parent stylesheet len=%d; appended dialog qss", len);
    return tok;
}

__attribute__((visibility("hidden")))
void qtfix_dialog_restore(void *token)
{
    if (!token)
        return;
    struct restore_token *tok = (struct restore_token *)token;
    if (qwidget_setStyleSheet)
        qwidget_setStyleSheet(tok->widget, &tok->orig);
    if (w_assign)
        w_assign(&tok->orig, &empty_qstorage);
    if (token_depth > 0)
        token_depth--;
    log_line("dialog closed: restored parent stylesheet");
}
