// Language Selector — macOS port of the Windows Notepad++ plugin
// (Abdellah Hassaine, MIT). Pops a language picker on new/extensionless tabs
// (optional) so syntax highlighting can be set without saving the file; a
// pinnable favourites list (MRU-evicted, configurable size) sits on top.
//
// Port notes vs. the Windows source (src/PluginDefinition.cpp):
//  * The language list is built from the HOST via NPPM_GETLANGUAGENAME over
//    the LangType range instead of the Windows build's hardcoded 96 entries —
//    same ids, and it can never drift from what this host actually supports.
//  * The owner-drawn Win32 combo dialog becomes an NSPanel with a grouped
//    NSPopUpButton (disabled "Favourites"/"All languages" headers), a
//    Favourite checkbox and OK/Cancel; Settings is a second small panel.
//  * HOST GATING: public 1.1.4 has NO plugin message that sets a buffer's
//    language (NPPM_SETCURRENTLANGTYPE and NPPM_SETBUFFERLANGTYPE are both
//    dispatched only from 1.1.5; the header defines them, the switch doesn't).
//    Applying is therefore self-gating: on 1.1.4 the call returns 0 and the
//    plugin explains once; on 1.1.5+ it fully works. Never raise npp-min.
//  * Shutdown suppression: the host emits NPPN_BEFORESHUTDOWN on the quit
//    path (in 1.1.4) — the Windows trick ports directly.
//  * Shown-buffer bookkeeping keeps intptr_t ids (buffer ids are 64-bit
//    pointers here) and also evicts on NPPN_FILECLOSED (FILEBEFORECLOSE is
//    1.1.5-only on this host).
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include <algorithm>
#include <cstring>
#include <ctime>
#include <string>
#include <vector>

namespace {

constexpr char CONFIG_FILE[] = "LanguageSelector.ini";
constexpr int kDefaultFavLimit = 5;
constexpr int kHeaderTag = -1000;

NppData nppData;
FuncItem funcItem[3];
int g_maxFavorites = kDefaultFavLimit;
bool g_autoShowOnNewTab = true;
bool g_isShuttingDown = false;
bool g_nppReady = false;
bool g_warnedApplyUnsupported = false;
std::vector<intptr_t> g_shownBuffers;

struct Language {
    std::string displayName;
    int id = 0;
    bool isFavorite = false;
    time_t favoriteTime = 0;
};
std::vector<Language> allLanguages;

intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

std::string configPath() {
    char dir[2048] = {};
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir), (intptr_t)dir);
    return std::string(dir) + "/" + CONFIG_FILE;
}

// Build the language list from the host (ids = Windows LangType values; the
// host's table is frozen to match). Unknown ids return 0/empty and are skipped.
void initializeLanguages() {
    allLanguages.clear();
    for (int id = 0; id <= 120; id++) {
        char name[1024] = {};
        intptr_t len = npp(NPPM_GETLANGUAGENAME, (uintptr_t)id, (intptr_t)name);
        if (len <= 0 || !name[0]) continue;
        Language l;
        l.displayName = name;
        l.id = id;
        allLanguages.push_back(std::move(l));
    }
}

int countFavorites() {
    int n = 0;
    for (const auto &l : allLanguages) if (l.isFavorite) n++;
    return n;
}
int findOldestFavorite() {
    time_t oldest = time(nullptr) + 1;
    int idx = -1;
    for (int i = 0; i < (int)allLanguages.size(); i++)
        if (allLanguages[i].isFavorite && allLanguages[i].favoriteTime <= oldest) {
            oldest = allLanguages[i].favoriteTime;
            idx = i;
        }
    return idx;
}
void pruneExcessFavorites() {
    while (countFavorites() > g_maxFavorites) {
        int oldest = findOldestFavorite();
        if (oldest < 0) break;
        allLanguages[oldest].isFavorite = false;
        allLanguages[oldest].favoriteTime = 0;
    }
}

// favourites by recency (newest first), then the rest alphabetically — the
// Windows display order.
std::vector<int> displayOrder() {
    std::vector<int> fav, rest;
    for (int i = 0; i < (int)allLanguages.size(); i++)
        (allLanguages[i].isFavorite ? fav : rest).push_back(i);
    std::sort(fav.begin(), fav.end(), [](int a, int b) {
        if (allLanguages[a].favoriteTime != allLanguages[b].favoriteTime)
            return allLanguages[a].favoriteTime > allLanguages[b].favoriteTime;
        return allLanguages[a].displayName < allLanguages[b].displayName;
    });
    std::sort(rest.begin(), rest.end(), [](int a, int b) {
        return allLanguages[a].displayName < allLanguages[b].displayName;
    });
    fav.insert(fav.end(), rest.begin(), rest.end());
    return fav;
}

void loadConfiguration() {
    if (allLanguages.empty()) initializeLanguages();
    NSString *contents = [NSString stringWithContentsOfFile:@(configPath().c_str())
                                                   encoding:NSUTF8StringEncoding error:nil];
    if (!contents) return;
    std::vector<int> favoriteIDs;
    for (NSString *rawLine in [contents componentsSeparatedByString:@"\n"]) {
        std::string line(rawLine.UTF8String ?: "");
        if (!line.empty() && line.back() == '\r') line.pop_back();
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = line.substr(0, eq), value = line.substr(eq + 1);
        if (key == "MaxFavorites") {
            try { g_maxFavorites = std::stoi(value); } catch (...) {}
            g_maxFavorites = std::max(1, std::min(10, g_maxFavorites));
        } else if (key == "AutoShowOnNewTab") {
            g_autoShowOnNewTab = (value == "1" || value == "true");
        } else if (key == "FavoriteIDs") {
            size_t st = 0;
            while (st <= value.size()) {
                size_t en = value.find(',', st);
                if (en == std::string::npos) en = value.size();
                std::string tok = value.substr(st, en - st);
                if (!tok.empty()) { try { favoriteIDs.push_back(std::stoi(tok)); } catch (...) {} }
                st = en + 1;
            }
        }
    }
    if (!favoriteIDs.empty()) {
        for (auto &l : allLanguages) { l.isFavorite = false; l.favoriteTime = 0; }
        time_t t = time(nullptr);
        for (int id : favoriteIDs)
            for (auto &l : allLanguages)
                if (l.id == id) { l.isFavorite = true; l.favoriteTime = t--; break; }
    }
}

void saveConfiguration() {
    std::string text = "MaxFavorites=" + std::to_string(g_maxFavorites) + "\n" +
                       "AutoShowOnNewTab=" + (g_autoShowOnNewTab ? "1" : "0") + "\nFavoriteIDs=";
    bool first = true;
    for (const auto &l : allLanguages)
        if (l.isFavorite) {
            if (!first) text += ",";
            text += std::to_string(l.id);
            first = false;
        }
    text += "\n";
    NSData *d = [NSData dataWithBytes:text.data() length:text.size()];
    [d writeToFile:@(configPath().c_str()) atomically:YES];
}

void applyLanguageToCurrentDoc(int langId) {
    // Self-gating: public 1.1.4 dispatches neither SETCURRENTLANGTYPE nor
    // SETBUFFERLANGTYPE (header-only there) — the call returns 0, and we say
    // why once. Fully works on host 1.1.5+.
    if (!npp(NPPM_SETCURRENTLANGTYPE, 0, langId) && !g_warnedApplyUnsupported) {
        g_warnedApplyUnsupported = true;
        npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE,
            (intptr_t)"Language Selector needs Nextpad++ 1.1.5 to set the language");
    }
}

} // namespace

// ─────────────────────────── picker dialog ──────────────────────────────────

@interface LangSelDialog : NSObject
@property(strong) NSPanel *panel;
@property(strong) NSPopUpButton *popup;
@property(strong) NSButton *favCheck;
@end

@implementation LangSelDialog

- (void)rebuildPopupSelecting:(int)langId {
    [self.popup removeAllItems];
    NSMenu *menu = self.popup.menu;
    std::vector<int> order = displayOrder();
    bool anyFav = countFavorites() > 0;
    if (anyFav) {
        NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:@"Favourites" action:nil keyEquivalent:@""];
        hdr.enabled = NO;
        hdr.tag = kHeaderTag;
        [menu addItem:hdr];
        for (int idx : order) {
            if (!allLanguages[idx].isFavorite) continue;
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@(allLanguages[idx].displayName.c_str())
                                                        action:nil keyEquivalent:@""];
            it.tag = allLanguages[idx].id;
            it.indentationLevel = 1;
            [menu addItem:it];
        }
    }
    NSMenuItem *hdrAll = [[NSMenuItem alloc] initWithTitle:@"All languages" action:nil keyEquivalent:@""];
    hdrAll.enabled = NO;
    hdrAll.tag = kHeaderTag;
    [menu addItem:hdrAll];
    for (int idx : order) {
        if (allLanguages[idx].isFavorite) continue;
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:@(allLanguages[idx].displayName.c_str())
                                                    action:nil keyEquivalent:@""];
        it.tag = allLanguages[idx].id;
        it.indentationLevel = 1;
        [menu addItem:it];
    }
    // select the requested language, else the first selectable row
    NSInteger sel = -1;
    for (NSInteger i = 0; i < menu.numberOfItems; i++)
        if ([menu itemAtIndex:i].tag == langId && langId != kHeaderTag) { sel = i; break; }
    if (sel < 0)
        for (NSInteger i = 0; i < menu.numberOfItems; i++)
            if ([menu itemAtIndex:i].tag != kHeaderTag) { sel = i; break; }
    if (sel >= 0) [self.popup selectItemAtIndex:sel];
    [self syncFavCheck];
}

- (int)selectedLangId {
    NSMenuItem *it = self.popup.selectedItem;
    return (it && it.tag != kHeaderTag) ? (int)it.tag : -1;
}

- (void)syncFavCheck {
    int langId = [self selectedLangId];
    bool fav = false;
    for (const auto &l : allLanguages)
        if (l.id == langId) { fav = l.isFavorite; break; }
    self.favCheck.state = fav ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)popupChanged:(id)sender { [self syncFavCheck]; }

- (void)favToggled:(id)sender {
    int langId = [self selectedLangId];
    if (langId < 0) return;
    for (auto &l : allLanguages) {
        if (l.id != langId) continue;
        if (!l.isFavorite) {
            if (countFavorites() >= g_maxFavorites) {
                int oldest = findOldestFavorite();
                if (oldest >= 0) {
                    allLanguages[oldest].isFavorite = false;
                    allLanguages[oldest].favoriteTime = 0;
                }
            }
            l.isFavorite = true;
            l.favoriteTime = time(nullptr);
        } else {
            l.isFavorite = false;
            l.favoriteTime = 0;
        }
        break;
    }
    [self rebuildPopupSelecting:langId];
}

- (void)okClicked:(id)sender { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancelClicked:(id)sender { [NSApp stopModalWithCode:NSModalResponseCancel]; }

- (void)run {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 340, 150)
                                            styleMask:NSWindowStyleMaskTitled
                                              backing:NSBackingStoreBuffered defer:NO];
    p.title = @"Select Language";
    self.panel = p;
    NSView *cv = p.contentView;

    NSTextField *label = [NSTextField labelWithString:@"Language for the current tab:"];
    label.frame = NSMakeRect(20, 112, 300, 20);
    [cv addSubview:label];

    self.popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(18, 80, 304, 26) pullsDown:NO];
    self.popup.target = self;
    self.popup.action = @selector(popupChanged:);
    [cv addSubview:self.popup];

    self.favCheck = [NSButton checkboxWithTitle:@"Favourite (pinned on top of the list)"
                                         target:self action:@selector(favToggled:)];
    self.favCheck.frame = NSMakeRect(20, 52, 300, 20);
    [cv addSubview:self.favCheck];

    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self action:@selector(okClicked:)];
    ok.frame = NSMakeRect(240, 12, 80, 28);
    ok.keyEquivalent = @"\r";
    [cv addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(156, 12, 80, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    // preselect the document's current language when the host can tell us
    int cur = -1;
    npp(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&cur);
    [self rebuildPopupSelecting:cur];

    [p center];
    NSModalResponse resp = [NSApp runModalForWindow:p];
    [p orderOut:nil];
    if (resp == NSModalResponseOK) {
        int langId = [self selectedLangId];
        if (langId >= 0) applyLanguageToCurrentDoc(langId);
    }
    saveConfiguration();   // favourites may have changed even on cancel (Windows saves on OK only; favourites-on-cancel kept too, deliberate)
}
@end

@interface LangSelSettings : NSObject
@property(strong) NSPanel *panel;
@property(strong) NSPopUpButton *limitPopup;
@property(strong) NSButton *autoShowCheck;
@end

@implementation LangSelSettings
- (void)okClicked:(id)sender { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancelClicked:(id)sender { [NSApp stopModalWithCode:NSModalResponseCancel]; }

- (void)run {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 320, 140)
                                            styleMask:NSWindowStyleMaskTitled
                                              backing:NSBackingStoreBuffered defer:NO];
    p.title = @"Language Selector Settings";
    self.panel = p;
    NSView *cv = p.contentView;

    NSTextField *label = [NSTextField labelWithString:@"Maximum favourites:"];
    label.frame = NSMakeRect(20, 102, 160, 20);
    [cv addSubview:label];
    self.limitPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(180, 98, 80, 26) pullsDown:NO];
    for (int i = 1; i <= 10; i++)
        [self.limitPopup addItemWithTitle:[NSString stringWithFormat:@"%d", i]];
    [self.limitPopup selectItemAtIndex:g_maxFavorites - 1];
    [cv addSubview:self.limitPopup];

    self.autoShowCheck = [NSButton checkboxWithTitle:@"Auto-show the picker on new tabs"
                                              target:nil action:nil];
    self.autoShowCheck.frame = NSMakeRect(20, 68, 280, 20);
    self.autoShowCheck.state = g_autoShowOnNewTab ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:self.autoShowCheck];

    NSButton *ok = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(okClicked:)];
    ok.frame = NSMakeRect(220, 12, 80, 28);
    ok.keyEquivalent = @"\r";
    [cv addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(136, 12, 80, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    [p center];
    NSModalResponse resp = [NSApp runModalForWindow:p];
    [p orderOut:nil];
    if (resp == NSModalResponseOK) {
        int oldLimit = g_maxFavorites;
        g_maxFavorites = (int)self.limitPopup.indexOfSelectedItem + 1;
        g_autoShowOnNewTab = self.autoShowCheck.state == NSControlStateValueOn;
        if (g_maxFavorites < oldLimit) pruneExcessFavorites();
        saveConfiguration();
    }
}
@end

namespace {

void showLanguageDialog() {
    if (allLanguages.empty()) initializeLanguages();
    LangSelDialog *dlg = [[LangSelDialog alloc] init];
    [dlg run];
}
void showSettingsDialog() {
    LangSelSettings *dlg = [[LangSelSettings alloc] init];
    [dlg run];
}
void showAbout() {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Language Selector 1.2";
    a.informativeText =
        @"Quickly select the programming language (and so the syntax highlighting) "
        @"for the current tab — without saving the file first.\n\n"
        @"• Auto-shows the picker on new/extensionless tabs (optional).\n"
        @"• Pin favourite languages on top of the list; when favourites are full, "
        @"the oldest is removed (size configurable in Settings).\n\n"
        @"Copyright © Abdellah Hassaine, May 2026 (MIT).\n"
        @"Setting the language requires Nextpad++ 1.1.5.";
    [a addButtonWithTitle:@"OK"];
    [a addButtonWithTitle:@"Website"];
    if ([a runModal] == NSAlertSecondButtonReturn)
        [[NSWorkspace sharedWorkspace] openURL:
            [NSURL URLWithString:@"https://github.com/hassaine-abdellah/npp-language-selector/"]];
}

bool currentTabHasExtension() {
    char ext[256] = {};
    npp(NPPM_GETEXTPART, sizeof(ext), (intptr_t)ext);
    return ext[0] != '\0';
}

// 300 ms delay before auto-show (upstream: lets the host finish rendering).
void autoShowSoon() {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!g_isShuttingDown && g_nppReady) showLanguageDialog();
    });
}

void setCommand(size_t i, const char *name, PFUNCPLUGINCMD f) {
    strncpy(funcItem[i]._itemName, name, sizeof(funcItem[i]._itemName) - 1);
    funcItem[i]._pFunc = f;
    funcItem[i]._init2Check = false;
    funcItem[i]._pShKey = nullptr;
}

} // namespace

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    setCommand(0, "Select Language", showLanguageDialog);
    setCommand(1, "Settings", showSettingsDialog);
    setCommand(2, "About", showAbout);
    loadConfiguration();
}
NPP_EXPORT const char *getName(void) { return "Language Selector"; }
NPP_EXPORT struct FuncItem *getFuncsArray(int *count) {
    *count = 3;
    return funcItem;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY: {
            g_nppReady = true;
            g_isShuttingDown = false;
            g_shownBuffers.clear();
            if (g_autoShowOnNewTab) {
                intptr_t buf = npp(NPPM_GETCURRENTBUFFERID);
                g_shownBuffers.push_back(buf);
                if (!currentTabHasExtension()) autoShowSoon();
            }
            return;
        }
        case NPPN_BEFORESHUTDOWN:
            g_isShuttingDown = true;
            g_nppReady = false;
            return;
    }
    if (g_isShuttingDown || !g_nppReady) return;

    switch (n->nmhdr.code) {
        case NPPN_BUFFERACTIVATED: {
            if (!g_autoShowOnNewTab) return;
            intptr_t buf = npp(NPPM_GETCURRENTBUFFERID);
            for (intptr_t id : g_shownBuffers)
                if (id == buf) return;
            g_shownBuffers.push_back(buf);
            if (!currentTabHasExtension()) autoShowSoon();
            break;
        }
        case NPPN_FILEBEFORECLOSE:   // 1.1.5-only here; FILECLOSED covers 1.1.4
        case NPPN_FILECLOSED: {
            intptr_t closing = (intptr_t)n->nmhdr.idFrom;
            g_shownBuffers.erase(
                std::remove(g_shownBuffers.begin(), g_shownBuffers.end(), closing),
                g_shownBuffers.end());
            break;
        }
    }
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
