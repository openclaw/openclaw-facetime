#import <Foundation/Foundation.h>

static NSMutableArray *messages;
static NSUInteger connectionFailures;

@interface FixtureController : NSObject
- (void)sendMessage:(NSDictionary *)message;
- (void)failConnection;
@end
@implementation FixtureController
- (void)failConnection { connectionFailures++; }
- (void)sendMessage:(NSDictionary *)message { [messages addObject:message]; }
@end

static void RunUnknownAction(NSDictionary *dictionary, FixtureController *controller) {
/* OPENCLAW_ACTION_FIELDS */
/* OPENCLAW_UNKNOWN_ACTION_ELSE */
}

static void Expect(BOOL condition, const char *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message); exit(1); }
}

int main(void) {
    @autoreleasepool {
        messages = [NSMutableArray array];
        RunUnknownAction(@{@"action": @"unknown", @"data": @{}, @"transactionId": @"tx"}, [FixtureController new]);
        Expect(messages.count == 1, "unknown action must send one reply");
        Expect([messages.lastObject[@"transactionId"] isEqual:@"tx"], "reply must keep the caller transaction");
        Expect([messages.lastObject[@"error"] isEqual:@"Unknown action"], "reply must name the unknown action");
        messages = [NSMutableArray array];
        RunUnknownAction(@{@"action": @"unknown", @"data": @{}}, [FixtureController new]);
        Expect(connectionFailures == 1 && messages.count == 0, "missing transaction must close without a reply");
        fputs("PASS: unknown authenticated actions return a transaction error\n", stderr);
    }
    return 0;
}
