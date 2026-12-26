#import "DriverKitClient.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <time.h>
#include <string.h>

static BOOL servicePropertyEquals(io_service_t service, CFStringRef key, CFStringRef expected) {
    if (service == IO_OBJECT_NULL) return NO;

    CFTypeRef value = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!value) return NO;

    BOOL equals = CFGetTypeID(value) == CFStringGetTypeID() && CFEqual(value, expected);
    CFRelease(value);
    return equals;
}

static BOOL isVirtualJoyConService(io_service_t service) {
    return servicePropertyEquals(service, CFSTR("IOUserClass"), CFSTR("VirtualJoyConDriver")) &&
           servicePropertyEquals(service, CFSTR("CFBundleIdentifier"), CFSTR("local.joycon2mac.driver")) &&
           servicePropertyEquals(service, CFSTR("IOUserServerName"), CFSTR("local.joycon2mac.driver"));
}

static io_service_t copyVirtualJoyConServiceFromIterator(io_iterator_t iterator) {
    io_service_t service = IO_OBJECT_NULL;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        if (isVirtualJoyConService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }
    return IO_OBJECT_NULL;
}

static io_service_t copyVirtualJoyConService(void) {
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                       IOServiceNameMatching("VirtualJoyConDriver"));
    if (service != IO_OBJECT_NULL) {
        if (isVirtualJoyConService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }

    service = IOServiceGetMatchingService(kIOMainPortDefault,
                                          IOServiceMatching("VirtualJoyConDriver"));
    if (service != IO_OBJECT_NULL) {
        if (isVirtualJoyConService(service)) {
            return service;
        }
        IOObjectRelease(service);
    }

    io_iterator_t iterator = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault,
                                                    IOServiceMatching("IOUserService"),
                                                    &iterator);
    if (kr != KERN_SUCCESS || iterator == IO_OBJECT_NULL) {
        return IO_OBJECT_NULL;
    }

    service = copyVirtualJoyConServiceFromIterator(iterator);
    IOObjectRelease(iterator);
    return service;
}

// Seconds awake; immune to wall-clock changes.
static CFTimeInterval DriverUptimeNow(void) {
    return (CFTimeInterval)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1.0e9;
}

// After this many back-to-back failures the user client is treated as dead
// (the dext was replaced, crashed, or unloaded) and reopened.
static const int kFailuresBeforeReconnect = 3;
static const CFTimeInterval kReconnectIntervalSeconds = 1.0;
static const CFTimeInterval kUserActivityIntervalSeconds = 2.0;

@interface DriverKitClient ()
@property (nonatomic, assign) io_service_t service;
@property (nonatomic, assign) io_connect_t connection;
@property (nonatomic, assign) BOOL isRunning;
@property (nonatomic, assign) NSUInteger connectionGeneration;
@end

@implementation DriverKitClient {
    BOOL _wantsConnection;
    BOOL _sdlOnly;
    int _consecutiveFailures;
    CFTimeInterval _lastConnectAttempt;
    CFTimeInterval _lastUserActivity;
    IOPMAssertionID _userActivityAssertion;
    NSUInteger _generationWithoutMotion;   // 0: none
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _service = IO_OBJECT_NULL;
        _connection = IO_OBJECT_NULL;
        _isRunning = NO;
        _userActivityAssertion = kIOPMNullAssertionID;
    }
    return self;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-missing-super-calls"
- (void)dealloc {
    [self stop];
}
#pragma clang diagnostic pop

- (BOOL)start {
    return [self startWithSDLOnlyMode:NO];
}

- (BOOL)startWithSDLOnlyMode:(BOOL)enabled {
    @synchronized (self) {
        // Remember the intent even if the dext is not there yet (it can lose
        // the race at login). Every later post retries the connection.
        _wantsConnection = YES;
        _sdlOnly = enabled;
        if (_isRunning) return YES;
        _lastConnectAttempt = DriverUptimeNow();
        return [self openConnectionLocked];
    }
}

// Caller holds @synchronized(self).
- (BOOL)openConnectionLocked {
    io_service_t service = copyVirtualJoyConService();
    if (service == IO_OBJECT_NULL) {
        return NO;
    }

    io_connect_t connection = IO_OBJECT_NULL;
    uint32_t type = _sdlOnly ? 1 : 0;
    kern_return_t ret = IOServiceOpen(service, mach_task_self(), type, &connection);
    if (ret != KERN_SUCCESS) {
        NSLog(@"[DriverKitClient] ✗ Failed to open connection: 0x%x", ret);
        IOObjectRelease(service);
        return NO;
    }

    _service = service;
    _connection = connection;
    _isRunning = YES;
    _consecutiveFailures = 0;
    _connectionGeneration += 1;
    NSLog(@"[DriverKitClient] ✓ Connected to VirtualJoyConDriver (SDL-only=%d, generation=%lu)",
          _sdlOnly, (unsigned long)_connectionGeneration);
    return YES;
}

// Caller holds @synchronized(self).
- (void)closeConnectionLocked {
    if (_connection != IO_OBJECT_NULL) {
        IOServiceClose(_connection);
        _connection = IO_OBJECT_NULL;
    }
    if (_service != IO_OBJECT_NULL) {
        IOObjectRelease(_service);
        _service = IO_OBJECT_NULL;
    }
    _isRunning = NO;
}

- (void)stop {
    @synchronized (self) {
        _wantsConnection = NO;
        [self closeConnectionLocked];
    }
}

// Returns a usable connection, reopening it if the previous one died. The
// reopen is throttled so a missing dext costs one registry lookup a second,
// not one per input packet.
- (io_connect_t)liveConnection {
    @synchronized (self) {
        if (_isRunning && _connection != IO_OBJECT_NULL) {
            return _connection;
        }
        if (!_wantsConnection) {
            return IO_OBJECT_NULL;
        }
        const CFTimeInterval now = DriverUptimeNow();
        if (now - _lastConnectAttempt < kReconnectIntervalSeconds) {
            return IO_OBJECT_NULL;
        }
        _lastConnectAttempt = now;
        return [self openConnectionLocked] ? _connection : IO_OBJECT_NULL;
    }
}

// Every call into the dext reports its result here. Reports used to be
// dropped forever once the user client went stale, because nothing ever
// reopened it.
- (BOOL)noteResult:(kern_return_t)ret forConnection:(io_connect_t)connection operation:(const char *)operation {
    @synchronized (self) {
        if (ret == KERN_SUCCESS) {
            _consecutiveFailures = 0;
            return YES;
        }
        if (connection != _connection) {
            return NO;   // already replaced by another thread
        }
        _consecutiveFailures += 1;
        if (_consecutiveFailures == 1) {
            NSLog(@"[DriverKitClient] %s failed: 0x%x", operation, ret);
        }
        if (_consecutiveFailures >= kFailuresBeforeReconnect) {
            NSLog(@"[DriverKitClient] Connection to the driver looks dead (0x%x); reopening", ret);
            [self closeConnectionLocked];
            _consecutiveFailures = 0;
            _lastConnectAttempt = 0;   // retry on the very next call
        }
        return NO;
    }
}

- (BOOL)callSelector:(uint32_t)selector
               input:(const void *)input
           inputSize:(size_t)inputSize
           operation:(const char *)operation {
    io_connect_t connection = [self liveConnection];
    if (connection == IO_OBJECT_NULL) return NO;
    size_t outputSize = 0;
    kern_return_t ret = IOConnectCallStructMethod(connection, selector, input, inputSize, NULL, &outputSize);
    return [self noteResult:ret forConnection:connection operation:operation];
}

- (void)declareUserActivity {
    @synchronized (self) {
        const CFTimeInterval now = DriverUptimeNow();
        if (now - _lastUserActivity < kUserActivityIntervalSeconds) {
            return;
        }
        _lastUserActivity = now;
    }
    // Tells the power manager a person is using the Mac: wakes a sleeping
    // display and restarts the idle timer. Without it, controller input sent
    // after the display has slept is swallowed instead of delivered.
    IOPMAssertionDeclareUserActivity(CFSTR("Joy-Con input"),
                                     kIOPMUserActiveLocal,
                                     &_userActivityAssertion);
}

- (BOOL)postGamepadReport:(struct JoyConReportData)report {
    // Method selector 0 for postGamepadReport
    return [self callSelector:0 input:&report inputSize:sizeof(report) operation:"post gamepad report"];
}

- (BOOL)postMotionReport:(struct JoyConMotionReportData)report {
    io_connect_t connection = [self liveConnection];
    if (connection == IO_OBJECT_NULL) return NO;
    @synchronized (self) {
        if (_generationWithoutMotion == _connectionGeneration) return NO;
    }
    size_t outputSize = 0;
    // Method selector 6 for postMotionReport
    kern_return_t ret = IOConnectCallStructMethod(connection, 6, &report, sizeof(report), NULL, &outputSize);
    if (ret == kIOReturnUnsupported) {
        // An older driver. The connection is fine, so this must not count as
        // a failure that reopens it.
        @synchronized (self) {
            _generationWithoutMotion = _connectionGeneration;
        }
        NSLog(@"[DriverKitClient] The installed driver has no motion support; update it from the app");
        return NO;
    }
    return [self noteResult:ret forConnection:connection operation:"post motion report"];
}

- (BOOL)postMouseReport:(struct JoyConMouseReportData)report {
    if (report.buttons != 0 || report.deltaX != 0 || report.deltaY != 0 || report.scroll != 0) {
        [self declareUserActivity];
    }
    // Method selector 1 for postMouseReport
    return [self callSelector:1 input:&report inputSize:sizeof(report) operation:"post mouse report"];
}

- (BOOL)postKeyboardReport:(struct JoyConKeyboardReportData)report {
    static const struct JoyConKeyboardReportData empty = {};
    if (memcmp(&report, &empty, sizeof(report)) != 0) {
        [self declareUserActivity];
    }
    return [self callSelector:5 input:&report inputSize:sizeof(report) operation:"post keyboard report"];
}

- (BOOL)postNFCReport:(struct JoyConNFCReportData)report {
    // Method selector 2 for postNFCReport
    return [self callSelector:2 input:&report inputSize:sizeof(report) operation:"post NFC report"];
}

- (BOOL)copyLatestRumbleReport:(struct JoyConRumbleReportData *)report {
    if (!report) return NO;
    io_connect_t connection = [self liveConnection];
    if (connection == IO_OBJECT_NULL) return NO;
    size_t outputSize = sizeof(*report);
    kern_return_t ret = IOConnectCallStructMethod(connection, 3, NULL, 0, report, &outputSize);
    if (![self noteResult:ret forConnection:connection operation:"copy rumble report"]) {
        return NO;
    }
    return outputSize == sizeof(*report);
}

- (BOOL)setSDLOnlyMode:(BOOL)enabled {
    @synchronized (self) {
        _sdlOnly = enabled;   // also applied when the connection is reopened
    }
    struct JoyConHIDModeData mode = {};
    mode.sdlOnly = enabled ? 1 : 0;
    return [self callSelector:4 input:&mode inputSize:sizeof(mode) operation:"set SDL-only mode"];
}

+ (uint32_t)convertButtonsToHID:(uint32_t)leftButtons rightButtons:(uint32_t)rightButtons dpadUp:(BOOL)up dpadDown:(BOOL)down dpadLeft:(BOOL)left dpadRight:(BOOL)right {
    // Button layout follows the W3C Standard Gamepad indices so browsers
    // (Chrome gamepad API), Game Pass, SDL's generic gamepad heuristic, and
    // most engines that hit unknown HID gamepads map them correctly:
    //   [0]=A [1]=B [2]=X [3]=Y
    //   [4]=L1 [5]=R1 [6]=L2 [7]=R2
    //   [8]=Select [9]=Start
    //   [10]=L3 [11]=R3
    //   [12]=Dpad↑ [13]=Dpad↓ [14]=Dpad← [15]=Dpad→
    //   [16]=Home [17]=Capture
    //
    // Face, shoulder, stick-click bits are unchanged from the previous
    // mapping — user confirmed in-game that A/B/X/Y, L/R, ZL/ZR, L3, R3,
    // Minus, Plus all work. Only the D-pad (was hat-only and therefore
    // invisible to standard-mapping consumers) moved to [12..15], and
    // Home/Capture slid over so nothing else lost its slot. Side rails
    // (SL/SR) were dropped — only 18 button bits fit in the descriptor
    // and they weren't reported as missing.
    //
    // Masks come from joycon2cpp/testapp/src/JoyConDecoder.cpp
    // BUTTON_*_MASK_LEFT / _MASK_RIGHT. ExtractButtonState(side) already
    // produces the 24-bit state these masks are designed against.
    (void)up;
    (void)down;
    (void)left;
    (void)right;
    uint32_t hidButtons = 0;

    // Face buttons (Right Joy-Con). Bottom/top pair is manually swapped
    // relative to pure positional mapping so B (bottom) -> Triangle and
    // X (top) -> Cross, matching games that hard-code PS layout.
    if (rightButtons & 0x000400) hidButtons |= (1u << 0);     // X (top)    -> Cross / A
    if (rightButtons & 0x000800) hidButtons |= (1u << 1);     // A (right)  -> Circle / B
    if (rightButtons & 0x000100) hidButtons |= (1u << 2);     // Y (left)   -> Square / X
    if (rightButtons & 0x000200) hidButtons |= (1u << 3);     // B (bottom) -> Triangle / Y

    // Shoulders / triggers.
    if (leftButtons  & 0x000040) hidButtons |= (1u << 4);     // L   -> L1
    if (rightButtons & 0x004000) hidButtons |= (1u << 5);     // R   -> R1
    if (leftButtons  & 0x000080) hidButtons |= (1u << 6);     // ZL  -> L2 (digital)
    if (rightButtons & 0x008000) hidButtons |= (1u << 7);     // ZR  -> R2 (digital)

    // System buttons.
    if (leftButtons  & 0x000100) hidButtons |= (1u << 8);     // Minus -> Select
    if (rightButtons & 0x000002) hidButtons |= (1u << 9);     // Plus  -> Start

    // Stick clicks.
    if (leftButtons  & 0x000800) hidButtons |= (1u << 10);    // L3
    if (rightButtons & 0x000004) hidButtons |= (1u << 11);    // R3

    // D-pad as dedicated buttons so standard-mapping consumers see it.
    // Bits are taken directly from the left Joy-Con state (same values
    // the hat switch already uses), so both the hat field in the HID
    // report and these individual button bits stay consistent.
    if (up)    hidButtons |= (1u << 12);                      // Dpad Up
    if (down)  hidButtons |= (1u << 13);                      // Dpad Down
    if (left)  hidButtons |= (1u << 14);                      // Dpad Left
    if (right) hidButtons |= (1u << 15);                      // Dpad Right

    // Meta.
    if (rightButtons & 0x000010) hidButtons |= (1u << 16);    // Home
    if (leftButtons  & 0x002000) hidButtons |= (1u << 17);    // Capture

    return hidButtons;
}

@end
