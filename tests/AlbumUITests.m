#import <XCTest/XCTest.h>

// Run only on a newly created simulator populated with synthetic media.
#if TARGET_OS_SIMULATOR
@interface AlbumUITests : XCTestCase
@end

@implementation AlbumUITests
- (XCUIElement *)button:(NSString *)prefix app:(XCUIApplication *)app {
    NSPredicate *match = [NSPredicate predicateWithFormat:@"label BEGINSWITH %@",prefix];
    return [[app.buttons matchingPredicate:match] firstMatch];
}
- (void)testAlbum {
    self.continueAfterFailure = NO;
    XCUIApplication *app = [[XCUIApplication alloc] initWithBundleIdentifier:@"club.mynet.gnb"];
    [app launch];
    XCUIElement *settings = [self button:@"设置" app:app];
    XCTAssertTrue([settings waitForExistenceWithTimeout:10]);
    [settings tap];
    XCUIElement *album = [self button:@"相册备份" app:app];
    XCTAssertTrue([album waitForExistenceWithTimeout:6]);
    [album tap];
    XCUIElement *denied = [self button:@"前往系统设置" app:app];
    XCUIElement *ask = [self button:@"允许访问" app:app];
    XCUIElement *browse = [self button:@"浏览已授权照片" app:app];
    XCTAssertTrue([[self button:@"配对与接收设置" app:app] waitForExistenceWithTimeout:5]);
    if (denied.exists || ask.exists) {
        NSLog(@"ALBUM_PERMISSION_%@",denied.exists ? @"DENIED" : @"UNREQUESTED");
        XCTAssertFalse([self button:@"开始备份" app:app].exists);
        return;
    }
    XCTAssertTrue([browse waitForExistenceWithTimeout:3]);
    [browse tap];
    XCUIElement *preview = [self button:@"预览备份" app:app];
    XCTAssertTrue([preview waitForExistenceWithTimeout:10]);
    NSLog(@"ALBUM_RESULT %@",preview.label);
    for (int attempt=0;attempt<4 && !preview.hittable;attempt++) [app swipeUp];
    XCTAssertTrue(preview.hittable);
    [preview tap];
    XCUIElement *send = [self button:@"开始备份" app:app];
    XCTAssertTrue([send waitForExistenceWithTimeout:5]);
    XCTAssertFalse(send.enabled);
    XCUIElement *measure = [self button:@"核算容量与重复项" app:app];
    XCTAssertTrue([measure waitForExistenceWithTimeout:8]);
    [measure tap];
    XCUIElement *size = [[app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"label BEGINSWITH %@",@"已知大小"]] firstMatch];
    XCTAssertTrue([size waitForExistenceWithTimeout:20]);
    NSLog(@"ALBUM_MEASURED %@",size.label);
    XCTAssertFalse(send.enabled);
    [[self button:@"返回修改" app:app] tap];
    NSLog(@"ALBUM_OFFLINE_PREVIEW_OK");
}
@end
#endif
