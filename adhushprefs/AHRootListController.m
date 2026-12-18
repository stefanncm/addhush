#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>
#import <dlfcn.h>

@interface AHRootListController : PSListController
@end

@implementation AHRootListController

// The "Excluded Apps" page is AltList's ATLApplicationListMultiSelectionController.
// Preferences only finds that class if AltList is loaded, so load it here, before
// Root.plist is read. Its path is taken relative to this bundle
// (<jbroot>/Library/PreferenceBundles/AdHushPrefs.bundle -> <jbroot>/Library/Frameworks),
// which is right for both rootless (/var/jb) and roothide (random jbroot).
+ (void)load {
    if (NSClassFromString(@"ATLApplicationListMultiSelectionController")) return;
    NSString *library = [[[NSBundle bundleForClass:self] bundlePath] stringByDeletingLastPathComponent].stringByDeletingLastPathComponent;
    NSString *altList = [library stringByAppendingPathComponent:@"Frameworks/AltList.framework/AltList"];
    if (!dlopen(altList.fileSystemRepresentation, RTLD_NOW))
        NSLog(@"[AdHush] could not load AltList at %@: %s", altList, dlerror());
}

- (NSArray *)specifiers {
    if (!_specifiers) _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    return _specifiers;
}

// AltList saves the excluded-apps list itself; make sure running apps hear about it.
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    notify_post("com.adhush.prefs/changed");
}

@end
