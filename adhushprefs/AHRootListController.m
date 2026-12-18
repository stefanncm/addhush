#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <notify.h>

@interface AHRootListController : PSListController
@end

@implementation AHRootListController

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
