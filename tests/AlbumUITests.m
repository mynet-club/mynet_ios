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
    XCTAssertTrue([[self button:@"接收设备" app:app] waitForExistenceWithTimeout:5]);
    if (denied.exists || ask.exists) {
        NSLog(@"ALBUM_PERMISSION_%@",denied.exists ? @"DENIED" : @"UNREQUESTED");
        XCTAssertFalse([self button:@"开始备份" app:app].exists);
        return;
    }
    for (int i=0; i<4 && (!browse.exists || !browse.hittable); i++) [app swipeUp];
    XCTAssertTrue([browse waitForExistenceWithTimeout:3]);
    [browse tap];
    XCUIElement *search = [self button:@"智能筛选" app:app];
    for (int i=0; i<4 && (!search.exists || !search.hittable); i++) [app swipeUp];
    XCTAssertTrue(search.hittable);
    XCTAssertFalse([self button:@"解析条件" app:app].exists);
    [search tap];
    XCUIElement *recent = [self button:@"近7天" app:app];
    for (int i=0; i<6 && (!recent.exists || !recent.hittable); i++) [app swipeUp];
    XCTAssertTrue(recent.hittable);
    [recent tap];
    XCUIElement *preview = [self button:@"预览备份" app:app];
    for (int i=0; i<6 && ![preview waitForExistenceWithTimeout:2]; i++) [app swipeUp];
    XCTAssertTrue(preview.exists);
    NSLog(@"ALBUM_RESULT %@",preview.label);
    XCTAssertEqualObjects(preview.label, @"预览备份 · 3 项");
    for (int attempt=0;attempt<4 && !preview.hittable;attempt++) [app swipeUp];
    XCTAssertTrue(preview.hittable);
    XCUIElement *invert = [self button:@"反选" app:app];
    [invert tap];
    XCTAssertEqualObjects(preview.label, @"预览备份 · 0 项");
    XCTAssertFalse(preview.enabled);
    [[self button:@"撤销" app:app] tap];
    XCTAssertEqualObjects(preview.label, @"预览备份 · 3 项");
    [preview tap];
    XCUIElement *send = [self button:@"开始备份" app:app];
    for (int i=0; i<4 && ![send waitForExistenceWithTimeout:2]; i++) [app swipeUp];
    XCTAssertTrue(send.exists);
    XCTAssertFalse(send.enabled);
    XCUIElement *measure = [self button:@"核算容量与重复项" app:app];
    XCTAssertTrue([measure waitForExistenceWithTimeout:8]);
    if (!measure.hittable) [app swipeDown];
    [measure tap];
    XCUIElement *size = [[app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"label BEGINSWITH %@",@"已知大小"]] firstMatch];
    XCTAssertTrue([size waitForExistenceWithTimeout:20]);
    XCUIElement *done = [[app.staticTexts matchingPredicate:[NSPredicate predicateWithFormat:@"label CONTAINS %@ AND label CONTAINS %@",@"已检查 3/3", @"无法核算 0 项"]] firstMatch];
    XCTAssertTrue([done waitForExistenceWithTimeout:15]);
    NSLog(@"ALBUM_MEASURED %@",size.label);
    if (!send.exists) [app swipeUp];
    XCTAssertTrue([send waitForExistenceWithTimeout:3]);
    XCTAssertFalse(send.enabled);
    [[self button:@"返回修改" app:app] tap];
    NSLog(@"ALBUM_OFFLINE_PREVIEW_OK");
}
@end
#endif
