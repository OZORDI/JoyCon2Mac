#import "BLEManager.h"
#import "PairingManager.h"
#include <iostream>
#include <cmath>
#include <algorithm>
#include <cstring>
#include <time.h>

static const uint16_t NINTENDO_MANUFACTURER_ID = 0x0553;
static NSString *const UUID_INPUT = @"ab7de9be-89fe-49ad-828f-118f09df7fd2";
static NSString *const UUID_COMMAND = @"649d4ac9-8eb7-4e6c-af44-1ea54fe5f005";
static NSString *const UUID_RESPONSE = @"c765a961-d9d8-4d36-a20a-5315b111836a";

@interface JoyConPeripheralContext : NSObject {
@public
    NFCReader _nfc;
}
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, strong) CBCharacteristic *inputCharacteristic;
@property (nonatomic, strong) CBCharacteristic *commandCharacteristic;
@property (nonatomic, strong) CBCharacteristic *responseCharacteristic;
@property (nonatomic, strong) CBCharacteristic *vibrationCharacteristic;
@property (nonatomic, strong) NSTimer *responseTimer;
@property (nonatomic, strong) NSMutableArray<NSData *> *commandQueue;
@property (nonatomic, strong) NSMutableArray<NSString *> *commandLabels;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *commandWaitsForProtocolResponse;
@property (nonatomic, assign) JoyConSide side;
@property (nonatomic, assign) BOOL initStarted;
@property (nonatomic, assign) BOOL isInitialized;
@property (nonatomic, assign) BOOL waitingForResponse;
@property (nonatomic, assign) BOOL commandInFlight;
@property (nonatomic, assign) BOOL currentCommandWaitsForProtocolResponse;
@property (nonatomic, assign) BOOL sideWasInferred;
@property (nonatomic, assign) BOOL characteristicsReady;
@property (nonatomic, assign) BOOL pairingPersistenceStarted;
@property (nonatomic, assign) BOOL startupLifecycleDone;
@property (nonatomic, assign) int initStep;
@property (nonatomic, assign) uint8_t ledMask;
@property (nonatomic, assign) NSUInteger inputPacketCount;
// Awake-time seconds (BLEUptimeNow) used by the liveness watchdog.
@property (nonatomic, assign) CFTimeInterval connectedAtUptime;
@property (nonatomic, assign) CFTimeInterval lastInputUptime;
// Bumped for every command put on the wire so a late timeout cannot cancel
// the command that followed it.
@property (nonatomic, assign) NSUInteger commandGeneration;
@property (nonatomic, assign) uint8_t currentCommandID;
@property (nonatomic, assign) BOOL imuAllZeroLastSeen;
@property (nonatomic, assign) uint8_t vibrationCounter;
@property (nonatomic, assign) uint8_t lastRumbleAmplitude;
@property (nonatomic, assign) BOOL hasLastRumbleAmplitude;
@property (nonatomic, strong) NSTimer *nfcPollTimer;
@end

@implementation JoyConPeripheralContext
- (instancetype)init {
    self = [super init];
    if (self) {
        _commandQueue = [NSMutableArray array];
        _commandLabels = [NSMutableArray array];
        _commandWaitsForProtocolResponse = [NSMutableArray array];
        _imuAllZeroLastSeen = YES;
    }
    return self;
}
@end

@interface BLEManager ()
- (void)schedulePairingPersistenceForContext:(JoyConPeripheralContext *)context delay:(NSTimeInterval)delay;
- (void)sendPairingPersistenceCommandsToContext:(JoyConPeripheralContext *)context;
@end

static uint16_t JoyConRumbleAmplitude10Bit(uint8_t amplitude) {
    if (amplitude == 0) {
        return 0;
    }
    return static_cast<uint16_t>(64 + ((static_cast<uint32_t>(amplitude) * 704 + 127) / 255));
}

static void FillJoyConVibrationMotorBlock(uint8_t *block, uint8_t counter, uint16_t amplitude) {
    if (!block || amplitude == 0) {
        return;
    }

    const uint16_t frequency0 = 512;
    const uint16_t frequency1 = 512;
    uint64_t packed = ((static_cast<uint64_t>(amplitude) & 0x3FF) << 30) |
                      ((static_cast<uint64_t>(frequency1) & 0x3FF) << 20) |
                      ((static_cast<uint64_t>(amplitude) & 0x3FF) << 10) |
                      (static_cast<uint64_t>(frequency0) & 0x3FF);

    block[0] = static_cast<uint8_t>((0x05 << 4) | (counter & 0x0F));
    for (size_t i = 0; i < 5; i++) {
        block[i + 1] = static_cast<uint8_t>((packed >> (8 * i)) & 0xFF);
    }
}

// Seconds the machine has been awake. Does not advance during system sleep,
// so a sleep/wake cycle is not mistaken for hours of silence, and it is
// immune to wall-clock changes (unlike NSDate).
static CFTimeInterval BLEUptimeNow(void) {
    return (CFTimeInterval)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1.0e9;
}

// A streaming Joy-Con sends ~66 packets/s. This much silence on a link that
// CoreBluetooth still reports as connected means the link is half-open.
static const CFTimeInterval kInputStallSeconds = 6.0;
// Connected but never produced a packet (service discovery, subscription or
// startup silently failed).
static const CFTimeInterval kStartupStallSeconds = 25.0;
// CoreBluetooth connection requests never time out on their own.
static const CFTimeInterval kConnectAttemptTimeoutSeconds = 12.0;
static const NSUInteger kMaxQueuedCommands = 64;

static CFTimeInterval BLEReconnectBackoffSeconds(NSInteger failedAttempts) {
    if (failedAttempts <= 0) return 0;
    return MIN(30.0, 2.0 * pow(2.0, (double)MIN(failedAttempts - 1, (NSInteger)4)));
}

@implementation BLEManager {
    JoyConDataCallback _dataCallback;
    JoyConStatusCallback _statusCallback;
    JoyConTelemetryCallback _telemetryCallback;
    JoyConNFCCallback _nfcCallback;
    BOOL _nfcWanted;  // scan whenever the right Joy-Con is ready
    NSMutableDictionary<NSString *, JoyConPeripheralContext *> *_contextsByPeripheralID;
    NSMutableDictionary<NSString *, NSNumber *> *_sideByPeripheralID;
    NSMutableDictionary<NSString *, NSNumber *> *_reconnectAttemptsByPeripheralID;
    NSMutableDictionary<NSString *, NSNumber *> *_lastConnectionAttemptByPeripheralID;  // BLEUptimeNow
    NSMutableDictionary<NSString *, CBPeripheral *> *_connectingPeripheralsByID;
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *_stallRecoveriesByPeripheralID;
    NSMutableSet<NSString *> *_selfCancelledPeripheralIDs;
    NSMutableSet<NSString *> *_reconnectSuppressedPeripheralIDs;
    NSTimer *_watchdogTimer;
    BOOL _autoReconnectEnabled;
    NSMutableDictionary<NSString *, CBPeripheral *> *_pendingPeripheralsByID;
    NSMutableDictionary<NSString *, NSString *> *_pendingNamesByID;
    NSMutableDictionary<NSString *, NSNumber *> *_pendingRSSIByID;
    NSMutableDictionary<NSString *, NSNumber *> *_pendingSideWasInferredByID;
    NSMutableSet<NSString *> *_connectingPeripheralIDs;
    NSMutableArray<NSString *> *_pendingInitializationPeripheralIDs;
    NSString *_startupOwnerPeripheralID;
    NSTimer *_findTimer;
    BOOL _findLeftActive;
    BOOL _findRightActive;
    NSUInteger _findPhase;
    BOOL _isShuttingDown;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        self.discoveredPeripherals = [NSMutableArray array];
        _contextsByPeripheralID = [NSMutableDictionary dictionary];
        _sideByPeripheralID = [NSMutableDictionary dictionary];
        _reconnectAttemptsByPeripheralID = [NSMutableDictionary dictionary];
        _lastConnectionAttemptByPeripheralID = [NSMutableDictionary dictionary];
        _connectingPeripheralsByID = [NSMutableDictionary dictionary];
        _stallRecoveriesByPeripheralID = [NSMutableDictionary dictionary];
        _selfCancelledPeripheralIDs = [NSMutableSet set];
        _reconnectSuppressedPeripheralIDs = [NSMutableSet set];
        _autoReconnectEnabled = YES;
        _pendingPeripheralsByID = [NSMutableDictionary dictionary];
        _pendingNamesByID = [NSMutableDictionary dictionary];
        _pendingRSSIByID = [NSMutableDictionary dictionary];
        _pendingSideWasInferredByID = [NSMutableDictionary dictionary];
        _connectingPeripheralIDs = [NSMutableSet set];
        _pendingInitializationPeripheralIDs = [NSMutableArray array];
        self.centralManager = [[CBCentralManager alloc] initWithDelegate:self queue:nil];

        __weak BLEManager *weakSelf = self;
        _watchdogTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                         repeats:YES
                                                           block:^(NSTimer * _Nonnull timer) {
            [weakSelf watchdogTick];
        }];
        _watchdogTimer.tolerance = 0.2;
    }
    return self;
}

#pragma mark - Liveness watchdog and recovery

- (void)setAutoReconnectEnabled:(BOOL)enabled {
    _autoReconnectEnabled = enabled;
    if (enabled) {
        [_reconnectSuppressedPeripheralIDs removeAllObjects];
        if (!_isShuttingDown && ![self hasBothSides]) {
            [self startScanning];
        }
    }
    [self emitTelemetry:"reconnect.policy"
                 detail:enabled ? @"autoReconnect=true" : @"autoReconnect=false"
                   side:JoyConSide::Left
                   name:nil];
}

// Runs once a second on the main run loop. Everything in here is a recovery
// path for a state CoreBluetooth will otherwise sit in forever.
- (void)watchdogTick {
    if (_isShuttingDown || self.centralManager.state != CBManagerStatePoweredOn) {
        return;
    }
    const CFTimeInterval now = BLEUptimeNow();

    for (NSString *peripheralID in _contextsByPeripheralID.allKeys) {
        JoyConPeripheralContext *context = _contextsByPeripheralID[peripheralID];
        if (!context) continue;
        if (context.inputPacketCount > 0) {
            const CFTimeInterval silence = now - context.lastInputUptime;
            if (silence > kInputStallSeconds) {
                [self recoverStalledContext:context
                                     reason:[NSString stringWithFormat:@"no input for %.1fs", silence]];
            }
        } else if (now - context.connectedAtUptime > kStartupStallSeconds) {
            [self recoverStalledContext:context reason:@"connected but never started streaming"];
        }
    }

    for (NSString *peripheralID in _connectingPeripheralIDs.allObjects) {
        NSNumber *startedAt = _lastConnectionAttemptByPeripheralID[peripheralID];
        if (startedAt && now - startedAt.doubleValue <= kConnectAttemptTimeoutSeconds) {
            continue;
        }
        CBPeripheral *peripheral = _connectingPeripheralsByID[peripheralID];
        NSNumber *sideValue = _sideByPeripheralID[peripheralID];
        JoyConSide side = sideValue ? (JoyConSide)sideValue.integerValue : JoyConSide::Left;
        [self emitTelemetry:"connect.timeout"
                     detail:[NSString stringWithFormat:@"no connection after %.0fs", kConnectAttemptTimeoutSeconds]
                       side:side
                       name:peripheral.name];
        [self emitStatus:"connectFailed" message:"Connection attempt timed out" side:side name:peripheral.name];
        [_connectingPeripheralIDs removeObject:peripheralID];
        [_connectingPeripheralsByID removeObjectForKey:peripheralID];
        if (peripheral) {
            [_selfCancelledPeripheralIDs addObject:peripheralID];
            [self.centralManager cancelPeripheralConnection:peripheral];
        }
        [self connectNextPendingPeripheralIfPossible];
        [self startScanning];
    }
}

- (void)recoverStalledContext:(JoyConPeripheralContext *)context reason:(NSString *)reason {
    NSString *peripheralID = [self keyForContext:context];
    const CFTimeInterval now = BLEUptimeNow();

    // If a device really does go quiet in normal operation, bouncing the link
    // every few seconds would be worse than the stall. After three recoveries
    // in ten minutes, leave that device alone for ten minutes.
    NSMutableArray<NSNumber *> *history = _stallRecoveriesByPeripheralID[peripheralID];
    if (!history) {
        history = [NSMutableArray array];
        _stallRecoveriesByPeripheralID[peripheralID] = history;
    }
    while (history.count > 0 && now - history.firstObject.doubleValue > 600.0) {
        [history removeObjectAtIndex:0];
    }
    if (history.count >= 3) {
        return;
    }
    [history addObject:@(now)];

    std::cout << "[BLE] Watchdog: " << [[self labelForSide:context.side] UTF8String]
              << " Joy-Con " << [reason UTF8String] << "; reconnecting" << std::endl;
    [self emitTelemetry:"watchdog.stall" detail:reason forContext:context];

    // Stop this context from being re-detected on the next tick.
    context.lastInputUptime = now;
    context.connectedAtUptime = now;

    [_selfCancelledPeripheralIDs addObject:peripheralID];
    if (context.peripheral) {
        [self.centralManager cancelPeripheralConnection:context.peripheral];
    }

    // didDisconnectPeripheral normally finishes the job. If CoreBluetooth has
    // lost track of the peripheral it never arrives, so finish it ourselves.
    __weak BLEManager *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        BLEManager *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf->_contextsByPeripheralID[peripheralID] == context) {
            [strongSelf teardownPeripheralID:peripheralID reason:@"watchdog forced teardown"];
            [strongSelf connectNextPendingPeripheralIfPossible];
            [strongSelf startScanning];
        }
    });
}

// Single exit path for a connection: called for a real disconnect, a watchdog
// recovery, and a Bluetooth reset. Safe to call for an unknown peripheral.
- (void)teardownPeripheralID:(NSString *)peripheralID reason:(NSString *)reason {
    JoyConPeripheralContext *context = _contextsByPeripheralID[peripheralID];
    const BOOL selfInitiated = [_selfCancelledPeripheralIDs containsObject:peripheralID];
    [_selfCancelledPeripheralIDs removeObject:peripheralID];

    if (context) {
        std::cout << "[BLE] Disconnected " << [[self labelForSide:context.side] UTF8String] << " Joy-Con" << std::endl;
        [self emitTelemetry:"connect.disconnected" detail:reason ?: @"Disconnected" forContext:context];
        [self emitStatus:"disconnected"
                 message:reason ? [reason UTF8String] : "Disconnected"
              forContext:context];
        [context.responseTimer invalidate];
        context.responseTimer = nil;
        [context.nfcPollTimer invalidate];
        context.nfcPollTimer = nil;
        if (context->_nfc.active()) {
            // The link is gone, so there is nobody to send a stop to.
            context->_nfc.send = nullptr;
            context->_nfc.Stop();
        }
        context.commandInFlight = NO;
        context.waitingForResponse = NO;
        [context.commandQueue removeAllObjects];
        [context.commandLabels removeAllObjects];
        [context.commandWaitsForProtocolResponse removeAllObjects];
        context.peripheral.delegate = nil;

        // With auto-reconnect off, a controller that drops stays dropped
        // until the user asks for a scan. Our own recoveries always reconnect.
        if (!_autoReconnectEnabled && !selfInitiated) {
            [_reconnectSuppressedPeripheralIDs addObject:peripheralID];
        }
    } else {
        std::cout << "[BLE] Disconnected Joy-Con" << std::endl;
    }

    [_contextsByPeripheralID removeObjectForKey:peripheralID];
    [_connectingPeripheralIDs removeObject:peripheralID];
    [_connectingPeripheralsByID removeObjectForKey:peripheralID];
    [_pendingInitializationPeripheralIDs removeObject:peripheralID];
    if ([_startupOwnerPeripheralID isEqualToString:peripheralID]) {
        _startupOwnerPeripheralID = nil;
        [self startNextQueuedInitializationIfPossible];
    }
}

// Bluetooth was switched off, reset, or lost authorisation. CoreBluetooth
// invalidates every CBPeripheral without calling didDisconnectPeripheral, so
// everything keyed by peripheral has to go or those devices are ignored
// forever once the radio returns.
- (void)purgeAllConnectionsWithReason:(NSString *)reason {
    for (NSString *peripheralID in _contextsByPeripheralID.allKeys) {
        [_selfCancelledPeripheralIDs addObject:peripheralID];
        [self teardownPeripheralID:peripheralID reason:reason];
    }
    [_selfCancelledPeripheralIDs removeAllObjects];
    [_connectingPeripheralIDs removeAllObjects];
    [_connectingPeripheralsByID removeAllObjects];
    [_pendingPeripheralsByID removeAllObjects];
    [_pendingNamesByID removeAllObjects];
    [_pendingRSSIByID removeAllObjects];
    [_pendingSideWasInferredByID removeAllObjects];
    [_pendingInitializationPeripheralIDs removeAllObjects];
    [_reconnectAttemptsByPeripheralID removeAllObjects];
    [_lastConnectionAttemptByPeripheralID removeAllObjects];
    [_stallRecoveriesByPeripheralID removeAllObjects];
    [self.discoveredPeripherals removeAllObjects];
    _startupOwnerPeripheralID = nil;
}

- (void)setDataCallback:(JoyConDataCallback)callback {
    _dataCallback = callback;
}

- (void)setStatusCallback:(JoyConStatusCallback)callback {
    _statusCallback = callback;
}

- (void)setTelemetryCallback:(JoyConTelemetryCallback)callback {
    _telemetryCallback = callback;
}

- (void)setNFCCallback:(JoyConNFCCallback)callback {
    _nfcCallback = callback;
}

- (void)emitStatus:(const char *)status message:(const char *)message forContext:(JoyConPeripheralContext *)context {
    if (_statusCallback && context) {
        const char *name = context.peripheral.name ? [context.peripheral.name UTF8String] : "";
        _statusCallback(context.side, status, message ?: "", name);
    }
}

- (void)emitStatus:(const char *)status message:(const char *)message side:(JoyConSide)side name:(NSString *)name {
    if (_statusCallback) {
        _statusCallback(side, status, message ?: "", name ? [name UTF8String] : "");
    }
}

- (NSString *)hexStringForData:(NSData *)data maxBytes:(NSUInteger)maxBytes {
    if (!data) {
        return @"";
    }

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger length = MIN(data.length, maxBytes);
    NSMutableString *hex = [NSMutableString stringWithCapacity:length * 3];
    for (NSUInteger i = 0; i < length; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
        if (i + 1 < length) {
            [hex appendString:@" "];
        }
    }
    if (data.length > maxBytes) {
        [hex appendFormat:@" ... (%lu bytes)", (unsigned long)data.length];
    }
    return hex;
}

- (NSString *)propertiesStringForCharacteristic:(CBCharacteristic *)characteristic {
    if (!characteristic) {
        return @"";
    }

    NSMutableArray<NSString *> *properties = [NSMutableArray array];
    CBCharacteristicProperties flags = characteristic.properties;
    if (flags & CBCharacteristicPropertyBroadcast) [properties addObject:@"broadcast"];
    if (flags & CBCharacteristicPropertyRead) [properties addObject:@"read"];
    if (flags & CBCharacteristicPropertyWriteWithoutResponse) [properties addObject:@"writeWithoutResponse"];
    if (flags & CBCharacteristicPropertyWrite) [properties addObject:@"write"];
    if (flags & CBCharacteristicPropertyNotify) [properties addObject:@"notify"];
    if (flags & CBCharacteristicPropertyIndicate) [properties addObject:@"indicate"];
    if (flags & CBCharacteristicPropertyAuthenticatedSignedWrites) [properties addObject:@"authenticatedSignedWrites"];
    if (flags & CBCharacteristicPropertyExtendedProperties) [properties addObject:@"extended"];
    if (flags & CBCharacteristicPropertyNotifyEncryptionRequired) [properties addObject:@"notifyEncryptionRequired"];
    if (flags & CBCharacteristicPropertyIndicateEncryptionRequired) [properties addObject:@"indicateEncryptionRequired"];
    return [properties componentsJoinedByString:@"|"];
}

- (void)emitTelemetry:(const char *)phase detail:(NSString *)detail forContext:(JoyConPeripheralContext *)context {
    if (_telemetryCallback && context) {
        const char *name = context.peripheral.name ? [context.peripheral.name UTF8String] : "";
        _telemetryCallback(context.side, phase, detail ? [detail UTF8String] : "", name);
    }
}

- (void)emitTelemetry:(const char *)phase detail:(NSString *)detail side:(JoyConSide)side name:(NSString *)name {
    if (_telemetryCallback) {
        _telemetryCallback(side, phase, detail ? [detail UTF8String] : "", name ? [name UTF8String] : "");
    }
}

- (void)startScanning {
    _isShuttingDown = NO;

    if (self.centralManager.state != CBManagerStatePoweredOn) {
        std::cout << "[BLE] Bluetooth not ready. Current state: " << (int)self.centralManager.state << std::endl;
        [self emitTelemetry:"scan.deferred"
                     detail:[NSString stringWithFormat:@"centralState=%ld", (long)self.centralManager.state]
                       side:JoyConSide::Left
                       name:nil];
        return;
    }

    std::cout << "[BLE] Scanning for left and right Joy-Con 2 controllers..." << std::endl;
    [self emitTelemetry:"scan.start" detail:@"allowDuplicates=true services=nil" side:JoyConSide::Left name:nil];
    [self emitStatus:"scanning" message:"Scanning for Joy-Con 2 controllers" side:JoyConSide::Left name:nil];
    [self emitStatus:"scanning" message:"Scanning for Joy-Con 2 controllers" side:JoyConSide::Right name:nil];
    [self.centralManager scanForPeripheralsWithServices:nil options:@{
        CBCentralManagerScanOptionAllowDuplicatesKey: @YES
    }];
}

- (void)stopScanning {
    [self.centralManager stopScan];
    std::cout << "[BLE] Stopped scanning." << std::endl;
    [self emitTelemetry:"scan.stop" detail:@"central scan stopped" side:JoyConSide::Left name:nil];
}

- (void)disconnect {
    _isShuttingDown = YES;
    [self emitTelemetry:"daemon.disconnect" detail:@"disconnect requested" side:JoyConSide::Left name:nil];
    [self setFindModeLeft:NO right:NO];
    [self stopScanning];
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [context.responseTimer invalidate];
        context.responseTimer = nil;
        if (context.peripheral.state != CBPeripheralStateDisconnected) {
            [self.centralManager cancelPeripheralConnection:context.peripheral];
        }
    }
    [_connectingPeripheralIDs removeAllObjects];
    [_pendingPeripheralsByID removeAllObjects];
    [_pendingNamesByID removeAllObjects];
    [_pendingRSSIByID removeAllObjects];
    [_pendingSideWasInferredByID removeAllObjects];
    [_pendingInitializationPeripheralIDs removeAllObjects];
    _startupOwnerPeripheralID = nil;
}

- (NSString *)keyForPeripheral:(CBPeripheral *)peripheral {
    return peripheral.identifier.UUIDString;
}

- (NSString *)labelForSide:(JoyConSide)side {
    return side == JoyConSide::Right ? @"Right" : @"Left";
}

- (BOOL)isNintendoAdvertisement:(NSDictionary<NSString *,id> *)advertisementData
                      peripheral:(CBPeripheral *)peripheral {
    NSString *deviceName = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: @"";
    NSString *lowerName = [deviceName lowercaseString];
    if ([lowerName containsString:@"nintendo"] ||
        [lowerName containsString:@"joy-con"] ||
        [lowerName containsString:@"joy con"] ||
        [lowerName containsString:@"joycon"] ||
        [lowerName containsString:@"switch"] ||
        [lowerName containsString:@"pro controller"]) {
        return YES;
    }

    NSData *manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey];
    if (!manufacturerData || manufacturerData.length < 2) {
        return NO;
    }

    const uint8_t *bytes = (const uint8_t *)manufacturerData.bytes;
    uint16_t companyID = bytes[0] | (bytes[1] << 8);
    if (companyID == NINTENDO_MANUFACTURER_ID) {
        return YES;
    }

    // Switch2-Controllers matches the Switch 2 controller payload marker
    // 03 7E inside the manufacturer payload, independent of the BLE company key.
    if (manufacturerData.length >= 4 && bytes[2] == 0x03 && bytes[3] == 0x7E) {
        return YES;
    }
    if (manufacturerData.length >= 6 && bytes[4] == 0x03 && bytes[5] == 0x7E) {
        return YES;
    }

    return NO;
}

- (JoyConSide)sideForPeripheralName:(NSString *)name {
    NSString *lowerName = [[name ?: @"" lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([lowerName containsString:@"right"] ||
        [lowerName containsString:@"joy-con (r"] ||
        [lowerName containsString:@"joy-con 2 (r"] ||
        [lowerName containsString:@"(r)"] ||
        [lowerName hasSuffix:@" r"] ||
        [lowerName hasSuffix:@"-r"]) {
        return JoyConSide::Right;
    }
    return JoyConSide::Left;
}

- (NSNumber *)explicitSideForPeripheralName:(NSString *)name {
    NSString *lowerName = [[name ?: @"" lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([lowerName containsString:@"right"] ||
        [lowerName containsString:@"joy-con (r"] ||
        [lowerName containsString:@"joy-con 2 (r"] ||
        [lowerName containsString:@"(r)"] ||
        [lowerName hasSuffix:@" r"] ||
        [lowerName hasSuffix:@"-r"]) {
        return @((NSInteger)JoyConSide::Right);
    }
    if ([lowerName containsString:@"left"] ||
        [lowerName containsString:@"joy-con (l"] ||
        [lowerName containsString:@"joy-con 2 (l"] ||
        [lowerName containsString:@"(l)"] ||
        [lowerName hasSuffix:@" l"] ||
        [lowerName hasSuffix:@"-l"]) {
        return @((NSInteger)JoyConSide::Left);
    }
    return nil;
}

- (JoyConSide)missingOrDefaultSide {
    if (![self hasContextForSide:JoyConSide::Left] && ![self hasPendingConnectionForSide:JoyConSide::Left]) {
        return JoyConSide::Left;
    }
    return JoyConSide::Right;
}

- (BOOL)hasContextForSide:(JoyConSide)side {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if (context.side == side &&
            context.peripheral.state != CBPeripheralStateDisconnected) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)hasPendingConnectionForSide:(JoyConSide)side {
    for (NSString *peripheralID in _connectingPeripheralIDs) {
        NSNumber *sideValue = _sideByPeripheralID[peripheralID];
        if (sideValue && (JoyConSide)sideValue.integerValue == side) {
            return YES;
        }
    }
    for (NSString *peripheralID in _pendingPeripheralsByID.allKeys) {
        NSNumber *sideValue = _sideByPeripheralID[peripheralID];
        if (sideValue && (JoyConSide)sideValue.integerValue == side) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)hasBothSides {
    return [self hasContextForSide:JoyConSide::Left] && [self hasContextForSide:JoyConSide::Right];
}

- (NSUInteger)activeOrPendingConnectionCount {
    NSUInteger count = _connectingPeripheralIDs.count;
    count += _pendingPeripheralsByID.count;
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if (context.peripheral.state != CBPeripheralStateDisconnected) {
            count++;
        }
    }
    return count;
}

- (void)beginConnectionToPeripheral:(CBPeripheral *)peripheral
                               side:(JoyConSide)side
                               name:(NSString *)deviceName
                               RSSI:(NSNumber *)RSSI
                    sideWasInferred:(BOOL)sideWasInferred {
    NSString *peripheralID = [self keyForPeripheral:peripheral];
    NSNumber *attemptValue = _reconnectAttemptsByPeripheralID[peripheralID] ?: @0;

    _sideByPeripheralID[peripheralID] = @((NSInteger)side);
    _lastConnectionAttemptByPeripheralID[peripheralID] = @(BLEUptimeNow());
    _reconnectAttemptsByPeripheralID[peripheralID] = @(attemptValue.integerValue + 1);
    [_connectingPeripheralIDs addObject:peripheralID];
    _connectingPeripheralsByID[peripheralID] = peripheral;

    std::cout << "[BLE] Connecting to " << [[self labelForSide:side] UTF8String]
              << " Joy-Con: " << [deviceName UTF8String]
              << (sideWasInferred ? " (side inferred)" : "")
              << " [RSSI: " << [RSSI intValue] << " dBm]" << std::endl;
    [self emitTelemetry:"connect.begin"
                 detail:[NSString stringWithFormat:@"name=%@ rssi=%@ sideInferred=%@ attempt=%ld",
                         deviceName, RSSI, sideWasInferred ? @"true" : @"false", (long)attemptValue.integerValue + 1]
                   side:side
                   name:deviceName];
    [self emitStatus:"connecting" message:"BLE peripheral found" side:side name:deviceName];
    [self.centralManager connectPeripheral:peripheral options:nil];
}

- (void)connectNextPendingPeripheralIfPossible {
    NSUInteger activeCount = 0;
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if (context.peripheral.state != CBPeripheralStateDisconnected) {
            activeCount++;
        }
    }
    if (_connectingPeripheralIDs.count > 0 || activeCount >= 2) {
        return;
    }

    for (NSString *peripheralID in _pendingPeripheralsByID.allKeys) {
        CBPeripheral *peripheral = _pendingPeripheralsByID[peripheralID];
        NSNumber *sideValue = _sideByPeripheralID[peripheralID];
        if (!peripheral || !sideValue) {
            [_pendingPeripheralsByID removeObjectForKey:peripheralID];
            [_pendingNamesByID removeObjectForKey:peripheralID];
            [_pendingRSSIByID removeObjectForKey:peripheralID];
            [_pendingSideWasInferredByID removeObjectForKey:peripheralID];
            continue;
        }

        JoyConSide side = (JoyConSide)sideValue.integerValue;
        if ([self hasContextForSide:side]) {
            [_pendingPeripheralsByID removeObjectForKey:peripheralID];
            [_pendingNamesByID removeObjectForKey:peripheralID];
            [_pendingRSSIByID removeObjectForKey:peripheralID];
            [_pendingSideWasInferredByID removeObjectForKey:peripheralID];
            continue;
        }

        NSString *deviceName = _pendingNamesByID[peripheralID] ?: peripheral.name ?: @"Unknown";
        NSNumber *RSSI = _pendingRSSIByID[peripheralID] ?: @0;
        BOOL sideWasInferred = _pendingSideWasInferredByID[peripheralID].boolValue;

        [_pendingPeripheralsByID removeObjectForKey:peripheralID];
        [_pendingNamesByID removeObjectForKey:peripheralID];
        [_pendingRSSIByID removeObjectForKey:peripheralID];
        [_pendingSideWasInferredByID removeObjectForKey:peripheralID];

        [self beginConnectionToPeripheral:peripheral
                                     side:side
                                     name:deviceName
                                     RSSI:RSSI
                          sideWasInferred:sideWasInferred];
        return;
    }
}

- (JoyConPeripheralContext *)contextForPeripheral:(CBPeripheral *)peripheral {
    return _contextsByPeripheralID[[self keyForPeripheral:peripheral]];
}

- (NSString *)keyForContext:(JoyConPeripheralContext *)context {
    if (!context || !context.peripheral) {
        return nil;
    }
    return [self keyForPeripheral:context.peripheral];
}

- (JoyConPeripheralContext *)contextForSide:(JoyConSide)side {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if (context.side == side &&
            context.peripheral.state == CBPeripheralStateConnected &&
            context.commandCharacteristic) {
            return context;
        }
    }
    return nil;
}

- (void)queueInitializationForContext:(JoyConPeripheralContext *)context reason:(NSString *)reason {
    NSString *peripheralID = [self keyForContext:context];
    if (!peripheralID) {
        return;
    }
    if (![_pendingInitializationPeripheralIDs containsObject:peripheralID]) {
        [_pendingInitializationPeripheralIDs addObject:peripheralID];
    }
    [self emitTelemetry:"init.queued"
                 detail:reason ?: @"another startup sequence is active"
             forContext:context];
    [self emitStatus:"queued" message:"Waiting for other Joy-Con startup commands" forContext:context];
}

- (void)startNextQueuedInitializationIfPossible {
    if (_startupOwnerPeripheralID != nil) {
        return;
    }

    while (_pendingInitializationPeripheralIDs.count > 0) {
        NSString *peripheralID = _pendingInitializationPeripheralIDs.firstObject;
        [_pendingInitializationPeripheralIDs removeObjectAtIndex:0];

        JoyConPeripheralContext *context = _contextsByPeripheralID[peripheralID];
        if (!context ||
            context.peripheral.state != CBPeripheralStateConnected ||
            !context.characteristicsReady ||
            context.initStarted ||
            context.isInitialized) {
            continue;
        }

        [self initializeIMUForContext:context];
        return;
    }
}

- (void)releaseStartupSlotForContext:(JoyConPeripheralContext *)context {
    NSString *peripheralID = [self keyForContext:context];
    if (!peripheralID || ![_startupOwnerPeripheralID isEqualToString:peripheralID]) {
        return;
    }

    _startupOwnerPeripheralID = nil;
    [self emitTelemetry:"init.slotReleased"
                 detail:@"startup command slot released"
             forContext:context];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self connectNextPendingPeripheralIfPossible];
        [self startNextQueuedInitializationIfPossible];
    });
}

- (void)schedulePairingPersistenceForContext:(JoyConPeripheralContext *)context delay:(NSTimeInterval)delay {
    NSString *peripheralID = [[self keyForContext:context] copy];
    if (!peripheralID || context.pairingPersistenceStarted) {
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        JoyConPeripheralContext *liveContext = self->_contextsByPeripheralID[peripheralID];
        if (!liveContext ||
            liveContext.pairingPersistenceStarted ||
            !liveContext.isInitialized ||
            liveContext.peripheral.state != CBPeripheralStateConnected) {
            return;
        }

        if (self->_startupOwnerPeripheralID != nil ||
            liveContext.commandInFlight ||
            liveContext.commandQueue.count > 0) {
            [self emitTelemetry:"pairing.defer"
                         detail:@"waiting for startup/command queue to go idle"
                     forContext:liveContext];
            [self schedulePairingPersistenceForContext:liveContext delay:1.0];
            return;
        }

        [self sendPairingPersistenceCommandsToContext:liveContext];
    });
}

- (JoyConPeripheralContext *)contextForCharacteristic:(CBCharacteristic *)characteristic peripheral:(CBPeripheral *)peripheral {
    JoyConPeripheralContext *context = [self contextForPeripheral:peripheral];
    if (!context) {
        return nil;
    }
    if ([characteristic isEqual:context.inputCharacteristic] ||
        [characteristic isEqual:context.responseCharacteristic] ||
        [characteristic isEqual:context.commandCharacteristic] ||
        [characteristic isEqual:context.vibrationCharacteristic]) {
        return context;
    }
    return nil;
}

#pragma mark - Command Sending

- (void)sendCommand:(NSData *)commandData {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [self enqueueCommand:commandData label:@"manual command" toContext:context];
    }
}

- (void)sendCommand:(NSData *)commandData toContext:(JoyConPeripheralContext *)context {
    [self enqueueCommand:commandData label:@"manual command" toContext:context];
}

- (void)enqueueCommand:(NSData *)commandData label:(NSString *)label toContext:(JoyConPeripheralContext *)context {
    [self enqueueCommand:commandData label:label waitsForProtocolResponse:YES toContext:context];
}

- (void)enqueueCommand:(NSData *)commandData
                 label:(NSString *)label
waitsForProtocolResponse:(BOOL)waitsForProtocolResponse
             toContext:(JoyConPeripheralContext *)context {
    if (!commandData || !context) {
        return;
    }
    if (context.commandQueue.count >= kMaxQueuedCommands) {
        // The link is not draining. Queueing more only delays recovery.
        [self emitTelemetry:"command.dropped"
                     detail:[NSString stringWithFormat:@"label=%@ queueDepth=%lu",
                             label ?: @"command", (unsigned long)context.commandQueue.count]
                 forContext:context];
        return;
    }
    [context.commandQueue addObject:commandData];
    [context.commandLabels addObject:label ?: @"command"];
    [context.commandWaitsForProtocolResponse addObject:@(waitsForProtocolResponse)];
    [self emitTelemetry:"command.enqueue"
                 detail:[NSString stringWithFormat:@"label=%@ waitsForProtocolResponse=%@ queueDepth=%lu bytes=%@",
                         label ?: @"command",
                         waitsForProtocolResponse ? @"true" : @"false",
                         (unsigned long)context.commandQueue.count,
                         [self hexStringForData:commandData maxBytes:24]]
             forContext:context];
    [self sendNextQueuedCommandForContext:context];
}

- (void)sendNextQueuedCommandForContext:(JoyConPeripheralContext *)context {
    if (context.commandInFlight || context.commandQueue.count == 0) {
        if (!context.commandInFlight && context.initStarted && !context.isInitialized && context.commandQueue.count == 0) {
            context.isInitialized = YES;
            std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String]
                      << " startup command sequence complete" << std::endl;
            [self emitTelemetry:"init.ready" detail:@"startup command queue drained" forContext:context];
            context.startupLifecycleDone = YES;
            [self emitTelemetry:"init.lifecycleReady"
                         detail:@"startup complete; pairing persistence deferred"
                     forContext:context];
            [self emitStatus:"ready" message:"Device ready" forContext:context];
            [self releaseStartupSlotForContext:context];
            [self schedulePairingPersistenceForContext:context delay:1.25];
            if (_nfcWanted && context.side == JoyConSide::Right) [self startNFCScanning];
        }
        return;
    }

    NSData *commandData = context.commandQueue.firstObject;
    NSString *label = context.commandLabels.firstObject;
    BOOL waitsForProtocolResponse = context.commandWaitsForProtocolResponse.firstObject.boolValue;
    [context.commandQueue removeObjectAtIndex:0];
    [context.commandLabels removeObjectAtIndex:0];
    [context.commandWaitsForProtocolResponse removeObjectAtIndex:0];

    if (!context.commandCharacteristic || !context.peripheral) {
        std::cout << "[BLE] Error: Command characteristic not available" << std::endl;
        context.commandInFlight = NO;
        [self sendNextQueuedCommandForContext:context];
        return;
    }

    const uint8_t *bytes = (const uint8_t *)commandData.bytes;
    context.commandGeneration += 1;
    context.commandInFlight = YES;
    context.waitingForResponse = waitsForProtocolResponse;
    context.currentCommandWaitsForProtocolResponse = waitsForProtocolResponse;
    context.currentCommandID = commandData.length > 0 ? bytes[0] : 0;

    std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String]
              << " " << [label UTF8String] << ": ";
    for (NSUInteger i = 0; i < commandData.length; i++) {
        printf("%02X ", bytes[i]);
    }
    std::cout << std::endl;
    [self emitTelemetry:"command.write"
                 detail:[NSString stringWithFormat:@"label=%@ waitsForProtocolResponse=%@ remainingQueue=%lu bytes=%@",
                         label ?: @"command",
                         waitsForProtocolResponse ? @"true" : @"false",
                         (unsigned long)context.commandQueue.count,
                         [self hexStringForData:commandData maxBytes:24]]
             forContext:context];

    CBCharacteristicWriteType writeType = CBCharacteristicWriteWithResponse;
    if (!(context.commandCharacteristic.properties & CBCharacteristicPropertyWrite) &&
        (context.commandCharacteristic.properties & CBCharacteristicPropertyWriteWithoutResponse)) {
        writeType = CBCharacteristicWriteWithoutResponse;
    }

    [self emitTelemetry:"command.writeMode"
                 detail:[NSString stringWithFormat:@"label=%@ mode=%@ properties=%@",
                         label ?: @"command",
                         writeType == CBCharacteristicWriteWithResponse ? @"withResponse" : @"withoutResponse",
                         [self propertiesStringForCharacteristic:context.commandCharacteristic]]
             forContext:context];

    [context.peripheral writeValue:commandData
                  forCharacteristic:context.commandCharacteristic
                               type:writeType];
    if (writeType == CBCharacteristicWriteWithoutResponse && !waitsForProtocolResponse) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self completeQueuedCommandForContext:context];
        });
        return;
    }
    // Every command that is waiting on something (a protocol response or
    // just the GATT write acknowledgement) gets a timeout. A lost ack used to
    // leave commandInFlight set forever, which froze this controller's queue
    // and, during startup, blocked the other Joy-Con from initialising.
    [self scheduleCommandTimeoutForContext:context label:label];
}

- (void)scheduleCommandTimeoutForContext:(JoyConPeripheralContext *)context label:(NSString *)label {
    [context.responseTimer invalidate];
    const NSUInteger generation = context.commandGeneration;
    context.responseTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                            repeats:NO
                                                              block:^(NSTimer * _Nonnull timer) {
        if (!context.commandInFlight || context.commandGeneration != generation) {
            return;
        }
        std::cout << "[BLE] Warning: No response for "
                  << [[self labelForSide:context.side] UTF8String]
                  << " " << [label UTF8String] << ", continuing" << std::endl;
        [self emitTelemetry:"command.timeout"
                     detail:[NSString stringWithFormat:@"label=%@", label ?: @"command"]
                 forContext:context];
        [self emitStatus:"commandTimeout" message:[label UTF8String] forContext:context];
        context.waitingForResponse = NO;
        context.commandInFlight = NO;
        context.currentCommandID = 0;
        [self sendNextQueuedCommandForContext:context];
    }];
}

- (void)completeQueuedCommandForContext:(JoyConPeripheralContext *)context {
    // Startup commands need a gap. A tag read is a dozen round trips, and the
    // tag has to be held still for all of them.
    const double gap = context.currentCommandID == nfc::kCommand ? 0.0 : 0.05;
    context.waitingForResponse = NO;
    context.commandInFlight = NO;
    context.currentCommandID = 0;
    [context.responseTimer invalidate];
    context.responseTimer = nil;
    [self emitTelemetry:"command.complete" detail:@"command completed" forContext:context];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gap * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self sendNextQueuedCommandForContext:context];
    });
}

- (void)initializeIMU {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [self initializeIMUForContext:context];
    }
}

- (void)initializeIMUForContext:(JoyConPeripheralContext *)context {
    if (context.initStarted || context.isInitialized) {
        return;
    }

    NSString *peripheralID = [self keyForContext:context];
    if (_startupOwnerPeripheralID != nil && ![_startupOwnerPeripheralID isEqualToString:peripheralID]) {
        [self queueInitializationForContext:context reason:@"another Joy-Con is still running startup commands"];
        return;
    }
    _startupOwnerPeripheralID = peripheralID;

    context.initStarted = YES;
    std::cout << "[BLE] Starting startup command sequence for "
              << [[self labelForSide:context.side] UTF8String]
              << " Joy-Con..." << std::endl;
    [self emitTelemetry:"init.start" detail:@"IMU enable -> 500ms -> IMU enable2 -> 200ms -> LED -> sound" forContext:context];
    [self emitStatus:"initializing" message:"Sending startup commands" forContext:context];

    // Send ONLY the first IMU-enable up front. We then schedule the second
    // IMU-enable 500 ms later (joycon2cpp's SendCustomCommands waits that
    // long between the two), followed by the LED + vibration 200 ms after
    // that (joycon2cpp's post-custom-command delay). Packing everything
    // into the queue with no spacing caused the IMU block in the input
    // packets to stay all-zero — the controller accepts the first write
    // but then discards the rest if they arrive too close together.
    [self enqueueCommand:[self dataFromHexString:@"0C91010200040000FF000000"]
                   label:@"imu enable step1 (0x02)"
waitsForProtocolResponse:NO
               toContext:context];

    __weak typeof(self) weakSelf = self;
    __weak JoyConPeripheralContext *weakContext = context;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        JoyConPeripheralContext *strongContext = weakContext;
        if (!strongSelf || !strongContext ||
            strongContext.peripheral.state != CBPeripheralStateConnected) {
            return;
        }
        [strongSelf enqueueCommand:[strongSelf dataFromHexString:@"0C91010400040000FF000000"]
                             label:@"imu enable step2 (0x04)"
          waitsForProtocolResponse:NO
                         toContext:strongContext];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            typeof(self) s = weakSelf;
            JoyConPeripheralContext *c = weakContext;
            if (!s || !c || c.peripheral.state != CBPeripheralStateConnected) {
                return;
            }
            [s configureVibrationForContext:c];
            [s setPlayerLED:c.ledMask forContext:c];
            [s sendPairingVibrationToContext:c];
        });
    });
}

- (void)scheduleResponseTimeoutForContext:(JoyConPeripheralContext *)context step:(int)step {
    [context.responseTimer invalidate];
    context.responseTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                            repeats:NO
                                                              block:^(NSTimer * _Nonnull timer) {
        if (!context.waitingForResponse) {
            return;
        }
        std::cout << "[BLE] Warning: No response for "
                  << [[self labelForSide:context.side] UTF8String]
                  << " IMU step " << step << ", continuing" << std::endl;
        context.waitingForResponse = NO;
        context.commandInFlight = NO;
        [self sendNextQueuedCommandForContext:context];
    }];
}

- (void)setPlayerLED:(uint8_t)ledMask {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [self setPlayerLED:ledMask forContext:context];
    }
}

- (void)setPlayerLED:(uint8_t)ledMask forContext:(JoyConPeripheralContext *)context {
    [self setPlayerLED:ledMask forContext:context label:@"set player LED"];
}

- (void)setPlayerLED:(uint8_t)ledMask forContext:(JoyConPeripheralContext *)context label:(NSString *)label {
    uint8_t cmdBytes[] = {0x09, 0x91, 0x01, 0x07, 0x00, 0x08, 0x00, 0x00,
                          ledMask, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};
    NSData *commandData = [NSData dataWithBytes:cmdBytes length:sizeof(cmdBytes)];
    [self enqueueCommand:commandData
                   label:label ?: @"set player LED"
waitsForProtocolResponse:NO
               toContext:context];
}

- (void)setPlayerLEDFallback:(uint8_t)ledMask forContext:(JoyConPeripheralContext *)context {
    uint8_t cmdBytes[] = {0x30, 0x01, 0x00, 0x30, 0x00, 0x08, 0x00, 0x00,
                          ledMask, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};
    NSData *commandData = [NSData dataWithBytes:cmdBytes length:sizeof(cmdBytes)];
    [self enqueueCommand:commandData
                   label:@"set player LED fallback"
waitsForProtocolResponse:NO
               toContext:context];
}

- (void)configureVibrationForContext:(JoyConPeripheralContext *)context {
    uint8_t cmdBytes[] = {
        0x0A, 0x91, 0x01, 0x08, 0x00, 0x14, 0x00, 0x00,
        0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0x35, 0x00, 0x46, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00
    };
    NSData *commandData = [NSData dataWithBytes:cmdBytes length:sizeof(cmdBytes)];
    [self enqueueCommand:commandData
                   label:@"configure vibration"
 waitsForProtocolResponse:NO
               toContext:context];
}

- (void)sendPairingVibration {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [self sendPairingVibrationToContext:context];
    }
}

- (void)sendPairingVibrationToContext:(JoyConPeripheralContext *)context {
    [self sendPairingVibrationToContext:context label:@"connected vibration"];
}

- (void)sendPairingVibrationToContext:(JoyConPeripheralContext *)context label:(NSString *)label {
    [self enqueueCommand:[self dataFromHexString:@"0A9101020004000003000000"]
                   label:label ?: @"connected vibration"
waitsForProtocolResponse:NO
               toContext:context];
}

- (NSData *)vibrationPacketForAmplitude:(uint8_t)amplitude counter:(uint8_t)counter {
    uint8_t packet[42] = {};
    uint16_t amplitude10Bit = JoyConRumbleAmplitude10Bit(amplitude);
    if (amplitude10Bit != 0) {
        FillJoyConVibrationMotorBlock(&packet[1], counter, amplitude10Bit);
        FillJoyConVibrationMotorBlock(&packet[17], counter, amplitude10Bit);
    }
    return [NSData dataWithBytes:packet length:sizeof(packet)];
}

- (void)sendRumbleAmplitude:(uint8_t)amplitude toContext:(JoyConPeripheralContext *)context {
    if (!context || !context.characteristicsReady || context.peripheral.state != CBPeripheralStateConnected) {
        return;
    }
    if (context.hasLastRumbleAmplitude && context.lastRumbleAmplitude == amplitude) {
        return;
    }

    context.hasLastRumbleAmplitude = YES;
    context.lastRumbleAmplitude = amplitude;

    if (!context.vibrationCharacteristic) {
        if (amplitude != 0) {
            [self sendPairingVibrationToContext:context label:@"rumble fallback sample"];
        }
        return;
    }

    NSData *packet = [self vibrationPacketForAmplitude:amplitude counter:context.vibrationCounter];
    context.vibrationCounter = (context.vibrationCounter + 1) & 0x0F;

    CBCharacteristicWriteType writeType = CBCharacteristicWriteWithoutResponse;
    if (!(context.vibrationCharacteristic.properties & CBCharacteristicPropertyWriteWithoutResponse) &&
        (context.vibrationCharacteristic.properties & CBCharacteristicPropertyWrite)) {
        writeType = CBCharacteristicWriteWithResponse;
    }

    [self emitTelemetry:"rumble.write"
                 detail:[NSString stringWithFormat:@"amplitude=%u counter=%u mode=%@ bytes=%@",
                         (unsigned)amplitude,
                         (unsigned)((context.vibrationCounter + 15) & 0x0F),
                         writeType == CBCharacteristicWriteWithResponse ? @"withResponse" : @"withoutResponse",
                         [self hexStringForData:packet maxBytes:24]]
             forContext:context];

    [context.peripheral writeValue:packet
                 forCharacteristic:context.vibrationCharacteristic
                              type:writeType];
}

- (BOOL)findModeActiveForContext:(JoyConPeripheralContext *)context {
    if (!context) {
        return NO;
    }
    return context.side == JoyConSide::Right ? _findRightActive : _findLeftActive;
}

- (void)sendFindPulse {
    static const uint8_t pattern[] = {
        255, 0, 220, 0,
        255, 0, 0,   0,
        170, 0, 255, 0,
        0,   0, 0,   0
    };
    const size_t patternCount = sizeof(pattern) / sizeof(pattern[0]);
    uint8_t amplitude = pattern[_findPhase % patternCount];
    _findPhase++;

    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if ([self findModeActiveForContext:context]) {
            [self sendRumbleAmplitude:amplitude toContext:context];
        }
    }
}

- (void)startFindTimerIfNeeded {
    if (_findTimer) {
        return;
    }
    _findPhase = 0;
    _findTimer = [NSTimer timerWithTimeInterval:0.10
                                         target:self
                                       selector:@selector(handleFindTimer:)
                                       userInfo:nil
                                        repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:_findTimer forMode:NSRunLoopCommonModes];
    [self sendFindPulse];
}

- (void)stopFindTimerIfIdle {
    if (_findLeftActive || _findRightActive) {
        return;
    }
    [_findTimer invalidate];
    _findTimer = nil;
    _findPhase = 0;
}

- (void)handleFindTimer:(NSTimer *)timer {
    (void)timer;
    if (!_findLeftActive && !_findRightActive) {
        [self stopFindTimerIfIdle];
        return;
    }
    [self sendFindPulse];
}

- (void)setFindModeLeft:(BOOL)leftActive right:(BOOL)rightActive {
    BOOL leftChanged = _findLeftActive != leftActive;
    BOOL rightChanged = _findRightActive != rightActive;
    _findLeftActive = leftActive;
    _findRightActive = rightActive;

    if (_findLeftActive || _findRightActive) {
        [self startFindTimerIfNeeded];
    } else {
        [self stopFindTimerIfIdle];
    }

    if (leftChanged && !leftActive) {
        for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
            if (context.side == JoyConSide::Left) {
                [self sendRumbleAmplitude:0 toContext:context];
            }
        }
    }
    if (rightChanged && !rightActive) {
        for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
            if (context.side == JoyConSide::Right) {
                [self sendRumbleAmplitude:0 toContext:context];
            }
        }
    }
}

- (void)setRumbleLowFrequency:(uint8_t)lowFrequency highFrequency:(uint8_t)highFrequency {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        if ([self findModeActiveForContext:context]) {
            continue;
        }
        uint8_t amplitude = context.side == JoyConSide::Right ? highFrequency : lowFrequency;
        [self sendRumbleAmplitude:amplitude toContext:context];
    }
}

- (void)sendPairingPersistenceCommands {
    for (JoyConPeripheralContext *context in _contextsByPeripheralID.allValues) {
        [self schedulePairingPersistenceForContext:context delay:0.0];
    }
}

- (void)sendPairingPersistenceCommandsToContext:(JoyConPeripheralContext *)context {
    if (!context ||
        context.pairingPersistenceStarted ||
        !context.isInitialized ||
        context.peripheral.state != CBPeripheralStateConnected) {
        return;
    }

    PairingManager *pairingManager = [PairingManager sharedManager];
    NSString *localMAC = [pairingManager getLocalBluetoothAddress];
    if (!localMAC) {
        std::cout << "[BLE] Skipping MAC persistence: local Bluetooth MAC unavailable" << std::endl;
        [self emitTelemetry:"pairing.skip" detail:@"local Bluetooth MAC unavailable" forContext:context];
        context.pairingPersistenceStarted = YES;
        return;
    }

    context.pairingPersistenceStarted = YES;
    [self emitTelemetry:"pairing.start"
                 detail:[NSString stringWithFormat:@"localMAC=%@", localMAC]
             forContext:context];
    [self enqueueCommand:[pairingManager generateMACBindingStep1:localMAC mac2:nil] label:@"save MAC step 1" toContext:context];
    [self enqueueCommand:[pairingManager generateMACBindingStep2] label:@"save MAC step 2" toContext:context];
    [self enqueueCommand:[pairingManager generateMACBindingStep3] label:@"save MAC step 3" toContext:context];
    [self enqueueCommand:[pairingManager generateMACBindingStep4] label:@"save MAC step 4" toContext:context];
}

- (NSData *)dataFromHexString:(NSString *)hexString {
    NSMutableData *data = [NSMutableData data];
    unsigned char byte;
    for (NSUInteger i = 0; i < hexString.length; i += 2) {
        NSString *byteString = [hexString substringWithRange:NSMakeRange(i, 2)];
        byte = (unsigned char)strtol([byteString UTF8String], NULL, 16);
        [data appendBytes:&byte length:1];
    }
    return data;
}

- (NSData *)switch2Command:(uint8_t)command
                    marker:(uint8_t)marker
                subcommand:(uint8_t)subcommand
                   payload:(const uint8_t *)payload
                    length:(NSUInteger)payloadLength {
    uint8_t header[8] = {
        command,
        0x91,
        marker,
        subcommand,
        0x00,
        (uint8_t)(payloadLength & 0xFF),
        (uint8_t)((payloadLength >> 8) & 0xFF),
        0x00
    };
    NSMutableData *data = [NSMutableData dataWithBytes:header length:sizeof(header)];
    if (payload && payloadLength > 0) {
        [data appendBytes:payload length:payloadLength];
    }
    return data;
}

- (NSData *)switch2Command:(uint8_t)command
                subcommand:(uint8_t)subcommand
                   payload:(const uint8_t *)payload
                    length:(NSUInteger)payloadLength {
    return [self switch2Command:command
                         marker:0x00
                     subcommand:subcommand
                        payload:payload
                         length:payloadLength];
}

#pragma mark - NFC

- (void)prepareNFCReaderForContext:(JoyConPeripheralContext *)context {
    if (context->_nfc.send) return;
    __weak typeof(self) weakSelf = self;
    __weak JoyConPeripheralContext *weakContext = context;

    context->_nfc.send = [weakSelf, weakContext](uint8_t subcommand, uint8_t marker,
                                                 const std::vector<uint8_t> &payload) {
        JoyConPeripheralContext *target = weakContext;
        if (target) [weakSelf sendNFCSubcommand:subcommand marker:marker payload:payload toContext:target];
    };
    context->_nfc.wake = [weakSelf, weakContext](double seconds) {
        JoyConPeripheralContext *target = weakContext;
        [target.nfcPollTimer invalidate];
        target.nfcPollTimer = [NSTimer scheduledTimerWithTimeInterval:seconds
                                                              repeats:NO
                                                                block:^(NSTimer *timer) {
            JoyConPeripheralContext *strongTarget = weakContext;
            if (strongTarget && weakSelf) strongTarget->_nfc.OnTimer();
        }];
    };
    context->_nfc.event = [weakSelf](const NFCReader::Event &event) {
        BLEManager *manager = weakSelf;
        if (manager && manager->_nfcCallback) manager->_nfcCallback(event);
    };
    context->_nfc.log = [weakSelf, weakContext](const char *phase, const std::string &detail) {
        JoyConPeripheralContext *target = weakContext;
        if (target) [weakSelf emitTelemetry:phase detail:@(detail.c_str()) forContext:target];
    };
}

- (void)sendNFCSubcommand:(uint8_t)subcommand
                   marker:(uint8_t)marker
                  payload:(const std::vector<uint8_t> &)payload
                toContext:(JoyConPeripheralContext *)context {
    [self enqueueCommand:[self switch2Command:nfc::kCommand
                                       marker:marker
                                   subcommand:subcommand
                                      payload:payload.data()
                                       length:payload.size()]
                   label:[NSString stringWithFormat:@"nfc 0x%02X", subcommand]
 waitsForProtocolResponse:YES
               toContext:context];
}

- (JoyConPeripheralContext *)nfcContext {
    JoyConPeripheralContext *context = [self contextForSide:JoyConSide::Right];
    if (!context) {
        [self emitTelemetry:"nfc.unavailable" detail:@"right Joy-Con is not connected"
                       side:JoyConSide::Right name:nil];
        return nil;
    }
    [self prepareNFCReaderForContext:context];
    return context;
}

- (BOOL)startNFCScanning {
    _nfcWanted = YES;
    JoyConPeripheralContext *context = [self nfcContext];
    if (!context.isInitialized) return NO;
    if (context->_nfc.active()) return YES;
    context->_nfc.Start();
    [self emitStatus:"nfcScanning" message:"NFC scanning active" forContext:context];
    return YES;
}

- (void)stopNFCScanning {
    _nfcWanted = NO;
    JoyConPeripheralContext *context = [self contextForSide:JoyConSide::Right];
    if (!context || !context->_nfc.active()) return;
    context->_nfc.Stop();
    [context.nfcPollTimer invalidate];
    context.nfcPollTimer = nil;
    [self emitStatus:"ready" message:"NFC scanning stopped" forContext:context];
}

- (BOOL)writeNFCTag:(const std::vector<uint8_t> &)uid userData:(const std::vector<uint8_t> &)userData {
    JoyConPeripheralContext *context = [self nfcContext];
    if (!context.isInitialized) return NO;
    _nfcWanted = YES;
    context->_nfc.Write(uid, userData);
    return YES;
}

- (void)cancelNFCWrite {
    JoyConPeripheralContext *context = [self contextForSide:JoyConSide::Right];
    if (context) context->_nfc.CancelWrite();
}

- (BOOL)sendNFCDiagnostic:(uint8_t)subcommand marker:(uint8_t)marker payload:(const std::vector<uint8_t> &)payload {
    // Reading only. The write commands always go through NFCReader, which
    // checks the tag first.
    static const uint8_t allowed[] = {nfc::kStartPolling, nfc::kStopPolling, nfc::kGetStatus,
                                      nfc::kReadTag, 0x0C, nfc::kReadBuffer};
    if (std::find(std::begin(allowed), std::end(allowed), subcommand) == std::end(allowed)) return NO;
    JoyConPeripheralContext *context = [self nfcContext];
    if (!context || context->_nfc.active()) return NO;
    [self sendNFCSubcommand:subcommand marker:marker payload:payload toContext:context];
    return YES;
}

#pragma mark - CBCentralManagerDelegate

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    switch (central.state) {
        case CBManagerStatePoweredOn:
            std::cout << "[BLE] Bluetooth powered on" << std::endl;
            [self emitTelemetry:"central.poweredOn" detail:@"CoreBluetooth ready" side:JoyConSide::Left name:nil];
            [self startScanning];
            break;
        case CBManagerStatePoweredOff:
            std::cout << "[BLE] Bluetooth powered off" << std::endl;
            [self emitTelemetry:"central.poweredOff" detail:@"Bluetooth is off" side:JoyConSide::Left name:nil];
            [self purgeAllConnectionsWithReason:@"Bluetooth turned off"];
            break;
        case CBManagerStateResetting:
            std::cout << "[BLE] Bluetooth resetting" << std::endl;
            [self emitTelemetry:"central.resetting" detail:@"Bluetooth stack restarting" side:JoyConSide::Left name:nil];
            [self purgeAllConnectionsWithReason:@"Bluetooth reset"];
            break;
        case CBManagerStateUnsupported:
            std::cout << "[BLE] Bluetooth not supported" << std::endl;
            [self emitTelemetry:"central.unsupported" detail:@"Bluetooth unsupported" side:JoyConSide::Left name:nil];
            break;
        case CBManagerStateUnauthorized:
            std::cout << "[BLE] Bluetooth unauthorized" << std::endl;
            [self emitTelemetry:"central.unauthorized" detail:@"Bluetooth permission denied" side:JoyConSide::Left name:nil];
            [self purgeAllConnectionsWithReason:@"Bluetooth permission denied"];
            break;
        default:
            std::cout << "[BLE] Bluetooth state: " << (int)central.state << std::endl;
            [self emitTelemetry:"central.state"
                         detail:[NSString stringWithFormat:@"state=%ld", (long)central.state]
                           side:JoyConSide::Left
                           name:nil];
            break;
    }
}

- (void)centralManager:(CBCentralManager *)central
 didDiscoverPeripheral:(CBPeripheral *)peripheral
     advertisementData:(NSDictionary<NSString *,id> *)advertisementData
                  RSSI:(NSNumber *)RSSI {
    if (![self isNintendoAdvertisement:advertisementData peripheral:peripheral]) {
        return;
    }

    NSString *peripheralID = [self keyForPeripheral:peripheral];
    if (_contextsByPeripheralID[peripheralID] ||
        [_connectingPeripheralIDs containsObject:peripheralID] ||
        _pendingPeripheralsByID[peripheralID]) {
        return;
    }

    if ([_reconnectSuppressedPeripheralIDs containsObject:peripheralID]) {
        return;
    }

    if ([self activeOrPendingConnectionCount] >= 2) {
        return;
    }

    NSString *deviceName = peripheral.name ?: advertisementData[CBAdvertisementDataLocalNameKey] ?: @"Unknown";
    NSNumber *explicitSide = [self explicitSideForPeripheralName:deviceName];
    BOOL sideWasInferred = (explicitSide == nil);
    JoyConSide side;
    if (explicitSide) {
        side = (JoyConSide)explicitSide.integerValue;
    } else {
        // A controller we have already seen keeps the side it had. Inferring
        // from arrival order again would swap left and right whenever both
        // drop and come back in the other order.
        NSNumber *rememberedSide = _sideByPeripheralID[peripheralID];
        JoyConSide remembered = rememberedSide ? (JoyConSide)rememberedSide.integerValue : JoyConSide::Left;
        if (rememberedSide && ![self hasContextForSide:remembered] && ![self hasPendingConnectionForSide:remembered]) {
            side = remembered;
        } else {
            side = [self missingOrDefaultSide];
        }
    }
    NSData *manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey];
    NSString *manufacturerHex = [self hexStringForData:manufacturerData maxBytes:32];

    [self emitTelemetry:"scan.candidate"
                 detail:[NSString stringWithFormat:@"name=%@ rssi=%@ manufacturer=%@ side=%@ inferred=%@",
                         deviceName,
                         RSSI,
                         manufacturerHex,
                         [self labelForSide:side],
                         sideWasInferred ? @"true" : @"false"]
                   side:side
                   name:deviceName];

    if (explicitSide && ([self hasContextForSide:side] || [self hasPendingConnectionForSide:side])) {
        std::cout << "[BLE] Ignoring additional " << [[self labelForSide:side] UTF8String]
                  << " Joy-Con candidate: " << [deviceName UTF8String] << std::endl;
        [self emitTelemetry:"scan.ignored"
                     detail:@"same side already active or pending"
                       side:side
                       name:deviceName];
        return;
    }

    // Short exponential backoff between attempts on the same device
    // (2s, 4s, 8s, 16s, then 30s). This was a flat three minutes, so one
    // failed attempt left a controller unusable for that long.
    NSNumber *lastAttempt = _lastConnectionAttemptByPeripheralID[peripheralID];
    NSNumber *attemptValue = _reconnectAttemptsByPeripheralID[peripheralID] ?: @0;
    if (lastAttempt && attemptValue.integerValue > 0) {
        const CFTimeInterval elapsed = BLEUptimeNow() - lastAttempt.doubleValue;
        const CFTimeInterval backoff = BLEReconnectBackoffSeconds(attemptValue.integerValue);
        if (elapsed < backoff) {
            return;
        }
    }

    if (![self.discoveredPeripherals containsObject:peripheral]) {
        [self.discoveredPeripherals addObject:peripheral];
    }

    if (_connectingPeripheralIDs.count > 0) {
        _sideByPeripheralID[peripheralID] = @((NSInteger)side);
        _pendingPeripheralsByID[peripheralID] = peripheral;
        _pendingNamesByID[peripheralID] = deviceName;
        _pendingRSSIByID[peripheralID] = RSSI;
        _pendingSideWasInferredByID[peripheralID] = @(sideWasInferred);
        std::cout << "[BLE] Queued " << [[self labelForSide:side] UTF8String]
                  << " Joy-Con: " << [deviceName UTF8String] << std::endl;
        [self emitTelemetry:"connect.queued"
                     detail:@"another BLE connection is in progress"
                       side:side
                       name:deviceName];
        [self emitStatus:"queued" message:"Waiting for current BLE connection" side:side name:deviceName];
        return;
    }

    [self beginConnectionToPeripheral:peripheral
                                 side:side
                                 name:deviceName
                                 RSSI:RSSI
                      sideWasInferred:sideWasInferred];
}

- (void)centralManager:(CBCentralManager *)central
  didConnectPeripheral:(CBPeripheral *)peripheral {
    NSString *peripheralID = [self keyForPeripheral:peripheral];
    JoyConSide side = (JoyConSide)(_sideByPeripheralID[peripheralID] ?: @((NSInteger)JoyConSide::Left)).integerValue;

    JoyConPeripheralContext *context = [[JoyConPeripheralContext alloc] init];
    context.peripheral = peripheral;
    context.side = side;
    context.sideWasInferred = ([self explicitSideForPeripheralName:peripheral.name] == nil);
    context.ledMask = side == JoyConSide::Left ? 0x01 : 0x02;
    context.connectedAtUptime = BLEUptimeNow();
    context.lastInputUptime = context.connectedAtUptime;
    _contextsByPeripheralID[peripheralID] = context;
    [_connectingPeripheralIDs removeObject:peripheralID];
    [_connectingPeripheralsByID removeObjectForKey:peripheralID];
    _reconnectAttemptsByPeripheralID[peripheralID] = @0;
    // A fresh connection starts with a clean slate: any "we cancelled this"
    // marker belongs to the attempt that just ended.
    [_selfCancelledPeripheralIDs removeObject:peripheralID];

    std::cout << "[BLE] Connected " << [[self labelForSide:side] UTF8String] << " Joy-Con. Discovering services..." << std::endl;
    [self emitTelemetry:"connect.connected" detail:@"CoreBluetooth didConnectPeripheral" forContext:context];
    [self emitStatus:"bleConnected" message:"Discovering services" forContext:context];
    peripheral.delegate = self;
    [peripheral discoverServices:nil];

    if ([self hasBothSides]) {
        [self stopScanning];
    } else {
        [self connectNextPendingPeripheralIfPossible];
    }
}

- (void)centralManager:(CBCentralManager *)central
didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    NSString *peripheralID = [self keyForPeripheral:peripheral];
    [_connectingPeripheralIDs removeObject:peripheralID];
    [_connectingPeripheralsByID removeObjectForKey:peripheralID];
    std::cout << "[BLE] Failed to connect: " << [[error localizedDescription] UTF8String] << std::endl;
    NSNumber *sideValue = _sideByPeripheralID[peripheralID];
    JoyConSide side = sideValue ? (JoyConSide)sideValue.integerValue : JoyConSide::Left;
    [self emitTelemetry:"connect.failed"
                 detail:error.localizedDescription ?: @"Connection failed"
                   side:side
                   name:peripheral.name];
    [self emitStatus:"connectFailed"
             message:error.localizedDescription ? [error.localizedDescription UTF8String] : "Connection failed"
                side:side
                name:peripheral.name];

    // Keep scanning. The per-device backoff in didDiscoverPeripheral paces
    // the retries; this used to wait between one and sixteen minutes.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        [self connectNextPendingPeripheralIfPossible];
        [self startScanning];
    });
}

- (void)centralManager:(CBCentralManager *)central
didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    NSString *peripheralID = [self keyForPeripheral:peripheral];
    [self teardownPeripheralID:peripheralID reason:error.localizedDescription ?: @"Disconnected"];

    if (!_isShuttingDown) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            [self connectNextPendingPeripheralIfPossible];
            [self startScanning];
        });
    }
}

#pragma mark - CBPeripheralDelegate

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) {
        std::cout << "[BLE] Error discovering services: " << [[error localizedDescription] UTF8String] << std::endl;
        JoyConPeripheralContext *failedContext = [self contextForPeripheral:peripheral];
        if (failedContext) {
            [self emitTelemetry:"services.failed" detail:error.localizedDescription ?: @"service discovery failed" forContext:failedContext];
        }
        return;
    }

    JoyConPeripheralContext *context = [self contextForPeripheral:peripheral];
    if (!context) {
        return;
    }
    std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String]
              << " discovered " << peripheral.services.count << " services" << std::endl;
    NSMutableArray<NSString *> *serviceUUIDs = [NSMutableArray array];
    for (CBService *service in peripheral.services) {
        [serviceUUIDs addObject:service.UUID.UUIDString];
        [peripheral discoverCharacteristics:nil forService:service];
    }
    [self emitTelemetry:"services.discovered"
                 detail:[NSString stringWithFormat:@"count=%lu uuids=%@",
                         (unsigned long)peripheral.services.count,
                         [serviceUUIDs componentsJoinedByString:@","]]
             forContext:context];
}

- (void)peripheral:(CBPeripheral *)peripheral
didDiscoverCharacteristicsForService:(CBService *)service
             error:(NSError *)error {
    if (error) {
        return;
    }

    JoyConPeripheralContext *context = [self contextForPeripheral:peripheral];
    if (!context) {
        return;
    }

    CBUUID *inputUUID = [CBUUID UUIDWithString:UUID_INPUT];
    CBUUID *commandUUID = [CBUUID UUIDWithString:UUID_COMMAND];
    CBUUID *responseUUID = [CBUUID UUIDWithString:UUID_RESPONSE];

    for (CBCharacteristic *characteristic in service.characteristics) {
        if ([characteristic.UUID isEqual:inputUUID]) {
            std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String] << " input characteristic" << std::endl;
            context.inputCharacteristic = characteristic;
            [peripheral setNotifyValue:YES forCharacteristic:characteristic];
            [self emitTelemetry:"characteristic.input"
                         detail:[NSString stringWithFormat:@"uuid=%@ properties=%@ notify=true",
                                 characteristic.UUID.UUIDString,
                                 [self propertiesStringForCharacteristic:characteristic]]
                     forContext:context];
        } else if ([characteristic.UUID isEqual:commandUUID]) {
            std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String] << " command characteristic" << std::endl;
            context.commandCharacteristic = characteristic;
            [self emitTelemetry:"characteristic.command"
                         detail:[NSString stringWithFormat:@"uuid=%@ properties=%@",
                                 characteristic.UUID.UUIDString,
                                 [self propertiesStringForCharacteristic:characteristic]]
                     forContext:context];
        } else if ([characteristic.UUID isEqual:responseUUID]) {
            std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String] << " response characteristic" << std::endl;
            context.responseCharacteristic = characteristic;
            [peripheral setNotifyValue:YES forCharacteristic:characteristic];
            [self emitTelemetry:"characteristic.response"
                         detail:[NSString stringWithFormat:@"uuid=%@ properties=%@ notify=true",
                                 characteristic.UUID.UUIDString,
                                 [self propertiesStringForCharacteristic:characteristic]]
                     forContext:context];
        }
    }

    if (!context.vibrationCharacteristic && context.commandCharacteristic) {
        NSUInteger commandIndex = [service.characteristics indexOfObject:context.commandCharacteristic];
        if (commandIndex != NSNotFound && commandIndex > 0) {
            for (NSInteger i = (NSInteger)commandIndex - 1; i >= 0; i--) {
                CBCharacteristic *candidate = service.characteristics[(NSUInteger)i];
                if ([candidate isEqual:context.inputCharacteristic] ||
                    [candidate isEqual:context.responseCharacteristic] ||
                    [candidate isEqual:context.commandCharacteristic]) {
                    continue;
                }
                if (candidate.properties & (CBCharacteristicPropertyWriteWithoutResponse | CBCharacteristicPropertyWrite)) {
                    context.vibrationCharacteristic = candidate;
                    std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String]
                              << " vibration characteristic" << std::endl;
                    [self emitTelemetry:"characteristic.vibration"
                                 detail:[NSString stringWithFormat:@"uuid=%@ properties=%@",
                                         candidate.UUID.UUIDString,
                                         [self propertiesStringForCharacteristic:candidate]]
                             forContext:context];
                    break;
                }
            }
        }
    }

    if (context.inputCharacteristic &&
        context.commandCharacteristic &&
        context.responseCharacteristic &&
        !context.characteristicsReady) {
        context.characteristicsReady = YES;
        [self emitTelemetry:"services.ready"
                     detail:@"input, command, and response characteristics discovered"
                 forContext:context];
        [self emitStatus:"servicesReady" message:"Nintendo characteristics discovered" forContext:context];
        NSString *peripheralID = [[self keyForPeripheral:peripheral] copy];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            JoyConPeripheralContext *readyContext = self->_contextsByPeripheralID[peripheralID];
            if (!readyContext || readyContext.peripheral.state != CBPeripheralStateConnected) {
                return;
            }
            [self initializeIMUForContext:readyContext];
        });
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(NSError *)error {
    if (error) {
        return;
    }

    JoyConPeripheralContext *context = [self contextForCharacteristic:characteristic peripheral:peripheral];
    if (!context) {
        return;
    }

    // Any notification proves the link is alive, including NFC frames and
    // command responses that never reach the input callback.
    context.lastInputUptime = BLEUptimeNow();

    NSData *data = characteristic.value;
    if ([characteristic isEqual:context.responseCharacteristic]) {
        std::cout << "[BLE] " << [[self labelForSide:context.side] UTF8String]
                  << " command response (" << data.length << " bytes)" << std::endl;
        const BOOL nfcResponse = context.side == JoyConSide::Right && data.length > 0
            && ((const uint8_t *)data.bytes)[0] == nfc::kCommand;
        if (nfcResponse) {
            [self emitTelemetry:"nfc.response" detail:[self hexStringForData:data maxBytes:192] forContext:context];
            context->_nfc.OnResponse((const uint8_t *)data.bytes, data.length);
        }
        [self emitTelemetry:"command.response"
                     detail:[NSString stringWithFormat:@"length=%lu bytes=%@",
                             (unsigned long)data.length,
                             [self hexStringForData:data maxBytes:nfcResponse ? 192 : 24]]
                 forContext:context];
        if (context.waitingForResponse) {
            const uint8_t *responseBytes = (const uint8_t *)data.bytes;
            if (data.length > 0 && responseBytes[0] != context.currentCommandID) {
                [self emitTelemetry:"command.responseIgnored"
                             detail:[NSString stringWithFormat:@"expectedCommand=%02X got=%02X",
                                     context.currentCommandID,
                                     responseBytes[0]]
                         forContext:context];
                return;
            }
            [self completeQueuedCommandForContext:context];
        }
        return;
    }

    if ([characteristic isEqual:context.inputCharacteristic]) {
        const uint8_t *bytes = (const uint8_t *)data.bytes;
        std::vector<uint8_t> buffer(bytes, bytes + data.length);
        if (_dataCallback) {
            _dataCallback(buffer, context.side);
        }
        context.inputPacketCount += 1;

        // Gyro diagnostics path. We want to be able to tell, at a glance,
        // whether:
        //   1. The Joy-Con is actually sending >= 0x3C-byte packets
        //      (header + buttons + sticks + mouse + battery + IMU).
        //   2. The IMU slice (0x30..0x3B) is literally all zeros — i.e. the
        //      IMU-enable command never took effect.
        //   3. The IMU slice has raw values but our decoder is eating them.
        //
        // To stay cheap, we only emit once for each distinct "state" of the
        // IMU slice: first packet, first non-zero IMU, every 600th packet.
        if (context.inputPacketCount <= 5 || context.inputPacketCount % 600 == 0) {
            NSString *hex = [self hexStringForData:data maxBytes:64];
            [self emitTelemetry:"input.packet"
                         detail:[NSString stringWithFormat:@"count=%lu length=%lu bytes=%@",
                                 (unsigned long)context.inputPacketCount,
                                 (unsigned long)data.length,
                                 hex]
                     forContext:context];
        }

        if (data.length >= 0x3C) {
            const uint8_t *b = bytes;
            int16_t rawAccelX = (int16_t)(b[0x30] | (b[0x31] << 8));
            int16_t rawAccelY = (int16_t)(b[0x32] | (b[0x33] << 8));
            int16_t rawAccelZ = (int16_t)(b[0x34] | (b[0x35] << 8));
            int16_t rawGyroX  = (int16_t)(b[0x36] | (b[0x37] << 8));
            int16_t rawGyroY  = (int16_t)(b[0x38] | (b[0x39] << 8));
            int16_t rawGyroZ  = (int16_t)(b[0x3A] | (b[0x3B] << 8));
            bool imuAllZero = (rawAccelX | rawAccelY | rawAccelZ |
                               rawGyroX | rawGyroY | rawGyroZ) == 0;
            if (imuAllZero != context.imuAllZeroLastSeen ||
                context.inputPacketCount == 1 ||
                context.inputPacketCount == 60 ||
                context.inputPacketCount % 600 == 0) {
                context.imuAllZeroLastSeen = imuAllZero;
                [self emitTelemetry:"imu.sample"
                             detail:[NSString stringWithFormat:@"count=%lu allZero=%@ accel=%d,%d,%d gyro=%d,%d,%d",
                                     (unsigned long)context.inputPacketCount,
                                     imuAllZero ? @"true" : @"false",
                                     rawAccelX, rawAccelY, rawAccelZ,
                                     rawGyroX, rawGyroY, rawGyroZ]
                         forContext:context];
            }
        } else if (context.inputPacketCount <= 5) {
            [self emitTelemetry:"imu.shortPacket"
                         detail:[NSString stringWithFormat:@"length=%lu (<0x3C so no IMU slice)",
                                 (unsigned long)data.length]
                     forContext:context];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didWriteValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(NSError *)error {
    JoyConPeripheralContext *context = [self contextForPeripheral:peripheral];
    BOOL isCommandWrite = context && [characteristic isEqual:context.commandCharacteristic];
    if (error) {
        NSString *sideLabel = context ? [self labelForSide:context.side] : @"Unknown";
        std::cout << "[BLE] Error writing " << [sideLabel UTF8String]
                  << " characteristic: " << [[error localizedDescription] UTF8String] << std::endl;
        if (context && isCommandWrite) {
            [self emitTelemetry:"command.writeFailed"
                         detail:error.localizedDescription ?: @"GATT write failed"
                     forContext:context];
            [self emitStatus:"writeFailed"
                     message:error.localizedDescription ? [error.localizedDescription UTF8String] : "GATT write failed"
                  forContext:context];
            context.waitingForResponse = NO;
            context.commandInFlight = NO;
            context.currentCommandID = 0;
            [context.responseTimer invalidate];
            context.responseTimer = nil;
            [self sendNextQueuedCommandForContext:context];
        }
        return;
    }

    if (isCommandWrite && context.commandInFlight && !context.currentCommandWaitsForProtocolResponse) {
        [self emitTelemetry:"command.writeAck" detail:@"CoreBluetooth write-with-response completed" forContext:context];
        [self completeQueuedCommandForContext:context];
    }
}

@end
