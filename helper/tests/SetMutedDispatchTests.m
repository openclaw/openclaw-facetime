#import <Foundation/Foundation.h>

@interface TUCall : NSObject {
    BOOL _muted;
    BOOL _uplinkMuted;
    BOOL _downlinkMuted;
}
@property BOOL verifiedFaceTime;
@property BOOL refuseDownlink;
@property int callStatus;
@property NSUInteger muteWrites;
@property NSUInteger uplinkWrites;
- (BOOL)setMuted:(BOOL)muted;
- (void)setUplinkMuted:(BOOL)muted;
- (BOOL)isMuted;
- (BOOL)isUplinkMuted;
- (void)setDownlinkMuted:(BOOL)muted;
- (BOOL)isDownlinkMuted;
- (BOOL)isSendingAudio;
- (BOOL)isSendingTransmission;
@end
@implementation TUCall
- (BOOL)setMuted:(BOOL)muted { _muted = muted; self.muteWrites++; return YES; }
- (void)setUplinkMuted:(BOOL)muted { _uplinkMuted = muted; self.uplinkWrites++; }
- (BOOL)isMuted { return _muted; }
- (BOOL)isUplinkMuted { return _uplinkMuted; }
- (void)setDownlinkMuted:(BOOL)muted { if (!self.refuseDownlink) { _downlinkMuted = muted; } }
- (BOOL)isDownlinkMuted { return _downlinkMuted; }
- (BOOL)isSendingAudio { return !_muted; }
- (BOOL)isSendingTransmission { return !_uplinkMuted; }
@end

static TUCall *currentCall;
static NSMutableArray *messages;
static NSUInteger audioActivations;
static NSUInteger callLookups;
static NSUInteger answers;
static BOOL pickupSuppressed;
static BOOL tapReady;

@interface TUConversation : NSObject
- (NSUUID *)UUID;
@end
@implementation TUConversation
- (NSUUID *)UUID { return nil; }
@end
@interface TUConversationManager : NSObject
@end
@implementation TUConversationManager
@end

@interface TUCallCenter : NSObject
+ (instancetype)sharedInstance;
- (TUCall *)callWithCallUUID:(NSString *)uuid;
- (TUConversation *)activeConversationForCall:(TUCall *)call;
- (void)answerOrJoinCall:(TUCall *)call;
@end
@implementation TUCallCenter
+ (instancetype)sharedInstance { static id center; if (!center) center = [self new]; return center; }
- (TUCall *)callWithCallUUID:(NSString *)uuid { callLookups++; return [uuid isEqual:@"call-1"] ? currentCall : nil; }
- (TUConversation *)activeConversationForCall:(TUCall *)call { return nil; }
- (void)answerOrJoinCall:(TUCall *)call {
    answers++;
    pickupSuppressed = call.isMuted && call.isUplinkMuted && (tapReady || call.isDownlinkMuted);
    call.callStatus = 1;
}
@end

static NSUInteger connectionFailures;
@interface NetworkController : NSObject
- (void)failConnection;
- (void)sendMessage:(NSDictionary *)message;
@end
@implementation NetworkController
- (void)failConnection { connectionFailures++; }
- (void)sendMessage:(NSDictionary *)message { [messages addObject:message]; }
@end

@interface FixtureHelper : NSObject
- (NSDictionary *)startConversationAudioForCall:(TUCall *)call muted:(BOOL)muted preserveVideo:(BOOL)preserveVideo;
@end
@implementation FixtureHelper
- (NSDictionary *)startConversationAudioForCall:(TUCall *)call muted:(BOOL)muted preserveVideo:(BOOL)preserveVideo {
    audioActivations++;
    return @{};
}
@end

static BOOL IsVerifiedFaceTimeCall(TUCall *call) { return call.verifiedFaceTime; }
static NSDictionary *CallTransportEvidence(TUCall *call) { return @{ @"facetime": @(call.verifiedFaceTime) }; }
/* OPENCLAW_CALL_FOR_ACTION */
static void RunSetMuted(NSDictionary *dictionary, NetworkController *controller, FixtureHelper *self) {
/* OPENCLAW_ACTION_FIELDS */
/* OPENCLAW_SET_MUTED_BODY */
}
static void RunAnswer(NSDictionary *dictionary, NetworkController *controller) {
/* OPENCLAW_ANSWER_ACTION_FIELDS */
/* OPENCLAW_ANSWER_BRANCH */
    } else {
/* OPENCLAW_UNKNOWN_ACTION_ELSE */
    }
}
static void Expect(BOOL condition, const char *message) {
    if (!condition) { fprintf(stderr, "FAIL: %s\n", message); exit(1); }
}
static void Reset(BOOL verified) {
    currentCall = [TUCall new];
    currentCall.verifiedFaceTime = verified;
    currentCall.callStatus = 4;
    messages = [NSMutableArray array];
    audioActivations = 0;
    callLookups = 0;
    connectionFailures = 0;
    answers = 0;
    pickupSuppressed = NO;
    tapReady = NO;
}
static void SendJSON(NSString *json, id transaction) {
    NSDictionary *data = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                        options:0 error:NULL];
    NSMutableDictionary *dictionary = [@{@"action": @"set-muted", @"data": data} mutableCopy];
    dictionary[@"transactionId"] = transaction;
    RunSetMuted(dictionary, [NetworkController new], [FixtureHelper new]);
}
static void ExpectNoAudioChanges(void) {
    Expect(currentCall.muteWrites == 0 && currentCall.uplinkWrites == 0 && audioActivations == 0,
           "rejected command must not change call or conversation audio");
}

int main(void) {
    @autoreleasepool {
        Reset(YES);
        RunAnswer(@{@"action": @"answer-call-muted-downlink", @"data": @{@"callUUID": @"call-1"}, @"transactionId": @"tx"}, [NetworkController new]);
        Expect(answers == 1 && pickupSuppressed, "incoming pickup must succeed without an active tap and keep both directions muted");
        Expect([messages.lastObject[@"downlink_muted"] isEqual:@YES], "pickup must attest downlink mute");
        tapReady = YES;
        SendJSON(@"{\"callUUID\":\"call-1\",\"muted\":false}", @"tx");
        Expect(!currentCall.isMuted && !currentCall.isUplinkMuted && !currentCall.isDownlinkMuted,
               "unmute after capture readiness must restore both call directions");
        Reset(YES);
        tapReady = YES;
        RunAnswer(@{@"action": @"answer-call", @"data": @{@"callUUID": @"call-1"}, @"transactionId": @"tx"}, [NetworkController new]);
        Expect(answers == 1 && pickupSuppressed && !currentCall.isDownlinkMuted,
               "legacy pickup must retain its tap-first uplink-only behavior");
        Reset(YES);
        currentCall.refuseDownlink = YES;
        RunAnswer(@{@"action": @"answer-call-muted-downlink", @"data": @{@"callUUID": @"call-1"}, @"transactionId": @"tx"}, [NetworkController new]);
        Expect(answers == 0 && messages.lastObject[@"error"] != nil,
               "failed downlink mute must refuse pickup");
        Reset(YES);
        [currentCall setDownlinkMuted:YES];
        currentCall.refuseDownlink = YES;
        SendJSON(@"{\"callUUID\":\"call-1\",\"muted\":false}", @"tx");
        ExpectNoAudioChanges();
        Expect(messages.lastObject[@"error"] != nil, "failed downlink unmute must refuse activation");
        for (NSString *value in @[@"0", @"1", @"0.5", @"null", @"\"true\"", @"[]", @"{}", @""]) {
            Reset(YES);
            NSString *field = value.length ? [NSString stringWithFormat:@",\"muted\":%@", value] : @"";
            SendJSON([NSString stringWithFormat:@"{\"callUUID\":\"call-1\"%@}", field], @"tx");
            ExpectNoAudioChanges();
            Expect(messages.lastObject[@"error"] != nil, "invalid muted value must return a command error");
        }
        for (id transaction in @[[NSNull null], @"", @1, @[], @{}]) {
            Reset(YES);
            SendJSON(@"{\"callUUID\":\"call-1\",\"muted\":false}", transaction);
            ExpectNoAudioChanges();
            Expect(connectionFailures == 1 && callLookups == 0 && messages.count == 0,
                   "malformed transaction must fail the connection before lookup or reply");
        }
        for (NSNumber *muted in @[@YES, @NO]) {
            Reset(YES);
            SendJSON([NSString stringWithFormat:@"{\"callUUID\":\"call-1\",\"muted\":%@}", muted.boolValue ? @"true" : @"false"], @"tx");
            Expect(currentCall.muteWrites == 1 && currentCall.uplinkWrites == 1 && audioActivations == 1,
                   "valid JSON boolean must reach each audio operation once");
            Expect([currentCall isMuted] == muted.boolValue && [currentCall isUplinkMuted] == muted.boolValue,
                   "call audio must follow the requested boolean");
            Expect([messages.lastObject[@"outcome"] isEqual:muted.boolValue ? @"safe-muted" : @"media-configured"],
                   "successful reply must describe the requested audio state");
        }
        Reset(NO);
        [currentCall setDownlinkMuted:YES];
        SendJSON(@"{\"callUUID\":\"call-1\",\"muted\":false}", @"tx");
        ExpectNoAudioChanges();
        Expect(currentCall.isDownlinkMuted, "rejected non-FaceTime unmute must preserve downlink mute");
        Expect(messages.lastObject[@"error"] != nil, "non-FaceTime unmute remains rejected");
        Reset(NO);
        SendJSON(@"{\"callUUID\":\"call-1\",\"muted\":true}", @"tx");
        Expect([currentCall isMuted], "safety muting remains available for an unverified call");
        Reset(YES);
        SendJSON(@"{\"callUUID\":\"absent\",\"muted\":true}", @"tx");
        ExpectNoAudioChanges();
        Expect([messages.lastObject[@"outcome"] isEqual:@"absent"], "absent call remains an explicit outcome");
        Reset(YES);
        SendJSON(@"{\"callUUID\":\"  call-1  \",\"muted\":true}", @"tx");
        Expect(callLookups == 1 && currentCall.isMuted, "lookup must trim the supplied UUID");
        for (NSString *value in @[@"null", @"1", @"[]", @"{}", @"\"\""]) {
            Reset(YES);
            SendJSON([NSString stringWithFormat:@"{\"callUUID\":%@,\"muted\":true}", value], @"tx");
            ExpectNoAudioChanges();
            Expect(messages.count == 1 && [messages.lastObject[@"outcome"] isEqual:@"absent"],
                   "non-string callUUID must be absent before audio changes");
            Expect(callLookups == 0, "invalid callUUID must never reach TelephonyUtilities");
        }
        fputs("PASS: set-muted dispatch validates JSON before call audio effects\n", stderr);
    }
    return 0;
}
