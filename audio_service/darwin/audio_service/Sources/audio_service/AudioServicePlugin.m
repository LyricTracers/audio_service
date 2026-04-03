#import "./include/audio_service/AudioServicePlugin.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>

static NSHashTable<AudioServicePlugin *> *plugins = nil;
static FlutterMethodChannel *handlerChannel = nil;
static FlutterResult startResult = nil;

static MPRemoteCommandCenter *commandCenter = nil;
#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
static MPNowPlayingSession *nowPlayingSession API_AVAILABLE(ios(16.0)) = nil;
static AVPlayer *dummyPlayer API_AVAILABLE(ios(16.0)) = nil;
#endif

static NSMutableDictionary *mediaItem = nil;
static long actionBits = 0;
static NSMutableArray *commands;
static BOOL _controlsUpdated = NO;
static enum AudioProcessingState processingState = ApsIdle;
static BOOL playing = NO;
static NSNumber *position = nil;
static NSNumber *bufferedPosition = nil;
static NSNumber *updateTime = nil;
static NSNumber *speed = nil;
static NSNumber *repeatMode = nil;
static NSNumber *shuffleMode = nil;
static NSNumber *fastForwardInterval = nil;
static NSNumber *rewindInterval = nil;
static MPMediaItemArtwork* artwork = nil;
static NSMutableDictionary *nowPlayingInfo = nil;

@implementation AudioServicePlugin {
    FlutterMethodChannel *_channel;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    @synchronized(self) {
        if (!plugins) {
            plugins = [NSHashTable weakObjectsHashTable];
        }
        AudioServicePlugin *instance = [[AudioServicePlugin alloc] initWithRegistrar:registrar];
        [registrar addMethodCallDelegate:instance channel:instance.channel];
        [plugins addObject:instance];
        if (!handlerChannel) {
            processingState = ApsIdle;
            position = @(0);
            bufferedPosition = @(0);
            long long msSinceEpoch = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
            updateTime = [NSNumber numberWithLongLong:msSinceEpoch];
            speed = @1.0;
            repeatMode = @0;
            shuffleMode = @0;
            nowPlayingInfo = [NSMutableDictionary new];
            handlerChannel = [FlutterMethodChannel
                methodChannelWithName:@"com.ryanheise.audio_service.handler.methods"
                      binaryMessenger:[registrar messenger]];
            [registrar addMethodCallDelegate:instance channel:handlerChannel];
        }
    }
}

- (instancetype)initWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    self = [super init];
    if (self) {
        _channel = [FlutterMethodChannel
            methodChannelWithName:@"com.ryanheise.audio_service.client.methods"
                  binaryMessenger:[registrar messenger]];
    }
    return self;
}

- (FlutterMethodChannel *)channel {
    return _channel;
}

- (void)invokeClientMethod:(NSString *)method arguments:(id _Nullable)arguments {
    for (AudioServicePlugin *plugin in plugins) {
        [plugin.channel invokeMethod:method arguments:arguments];
    }
}

- (void)invokeClientMethod:(NSString *)method arguments:(id _Nullable)arguments result:(FlutterResult)result {
    for (AudioServicePlugin *plugin in plugins) {
        [plugin.channel invokeMethod:method arguments:arguments result:result];
    }
}

- (void)activateAudioSession {
#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    if (@available(iOS 11.0, *)) {
        [session setCategory:AVAudioSessionCategoryPlayback
                  mode:AVAudioSessionModeDefault
               options:AVAudioSessionCategoryOptionMixWithOthers
                 error:&error];
    } else {
        [session setCategory:AVAudioSessionCategoryPlayback error:&error];
    }
    [session setActive:YES error:&error];
#endif
}

- (void)activateCommandCenter {
    [self activateAudioSession];

#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
    if (@available(iOS 16.0, *)) {
        if (!dummyPlayer) {
            dummyPlayer = [[AVPlayer alloc] init];
        }
        if (!nowPlayingSession) {
            nowPlayingSession = [[MPNowPlayingSession alloc] initWithPlayers:@[dummyPlayer]];
            nowPlayingSession.automaticallyPublishesNowPlayingInfo = NO;
            [nowPlayingSession becomeActiveIfPossibleWithCompletion:nil];
        }
        commandCenter = nowPlayingSession.remoteCommandCenter;
    } else {
        commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
    }
#else
    commandCenter = [MPRemoteCommandCenter sharedCommandCenter];
#endif

    commands = [NSMutableArray arrayWithArray:@[
        commandCenter.stopCommand,
        commandCenter.pauseCommand,
        commandCenter.playCommand,
        commandCenter.skipBackwardCommand,
        commandCenter.previousTrackCommand,
        commandCenter.nextTrackCommand,
        commandCenter.skipForwardCommand,
        [NSNull null],
        [NSNull null],
        commandCenter.togglePlayPauseCommand,
        [NSNull null],
        [NSNull null],
        [NSNull null],
        [NSNull null],
        [NSNull null],
        [NSNull null],
        [NSNull null],
        [NSNull null],
        commandCenter.changeRepeatModeCommand,
        [NSNull null],
        [NSNull null],
        commandCenter.changeShuffleModeCommand,
        commandCenter.seekBackwardCommand,
        commandCenter.seekForwardCommand,
        commandCenter.changePlaybackRateCommand,
    ]];

    if (@available(iOS 9.1, macOS 10.12.2, *)) {
        commands[8] = commandCenter.changePlaybackPositionCommand;
    }

    commandCenter.changePlaybackRateCommand.enabled = YES;
    commandCenter.togglePlayPauseCommand.enabled = YES;
    [commandCenter.togglePlayPauseCommand addTarget:self action:@selector(togglePlayPause:)];

    if (@available(iOS 9.0, macOS 10.12.2, *)) {
        commandCenter.enableLanguageOptionCommand.enabled = NO;
        commandCenter.disableLanguageOptionCommand.enabled = NO;
    }
    commandCenter.ratingCommand.enabled = NO;
    commandCenter.likeCommand.enabled = NO;
    commandCenter.dislikeCommand.enabled = NO;
    commandCenter.bookmarkCommand.enabled = NO;
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    if ([@"configure" isEqualToString:call.method]) {
        NSDictionary *args = call.arguments;
        NSDictionary *configMap = args[@"config"];
        fastForwardInterval = configMap[@"fastForwardInterval"];
        rewindInterval = configMap[@"rewindInterval"];
        result(@{});

    } else if ([@"setState" isEqualToString:call.method]) {
        NSDictionary *args = call.arguments;
        NSDictionary *stateMap = args[@"state"];
        long long msSinceEpoch;
        if (stateMap[@"updateTime"] != [NSNull null]) {
            msSinceEpoch = [stateMap[@"updateTime"] longLongValue];
        } else {
            msSinceEpoch = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
        }
        actionBits = 0;
        NSArray *controlsArray = stateMap[@"controls"];
        for (NSDictionary *control in controlsArray) {
            NSNumber *actionIndex = control[@"action"];
            actionBits |= 1 << [actionIndex intValue];
        }
        NSArray *systemActionsArray = stateMap[@"systemActions"];
        for (NSNumber *actionIndex in systemActionsArray) {
            actionBits |= 1 << [actionIndex intValue];
        }
        processingState = [stateMap[@"processingState"] intValue];
        BOOL oldPlaying = playing;
        NSNumber *oldSpeed = speed;
        NSNumber *oldPosition = position;
        playing = [stateMap[@"playing"] boolValue];
        position = stateMap[@"updatePosition"];
        bufferedPosition = stateMap[@"bufferedPosition"];
        speed = stateMap[@"speed"];
        repeatMode = stateMap[@"repeatMode"];
        shuffleMode = stateMap[@"shuffleMode"];
        updateTime = @(msSinceEpoch);

        if (playing && !commandCenter) {
            [self activateCommandCenter];
        }
        [self updateControls];

        if (playing != oldPlaying ||
            speed.doubleValue != oldSpeed.doubleValue ||
            position.longLongValue != oldPosition.longLongValue) {
            [self updateNowPlayingInfo];
        }
        result(@{});

    } else if ([@"setQueue" isEqualToString:call.method]) {
        result(@{});

    } else if ([@"setMediaItem" isEqualToString:call.method]) {
        NSDictionary *args = (NSDictionary *)call.arguments;
        mediaItem = args[@"mediaItem"];
        NSString* artUri = mediaItem[@"artUri"];
        artwork = nil;
        if (![artUri isEqual:[NSNull null]]) {
            id artCacheFilePath = [NSNull null];
            NSDictionary* extras = mediaItem[@"extras"];
            if (![extras isEqual:[NSNull null]]) {
                artCacheFilePath = extras[@"artCacheFile"];
            }
            if (![artCacheFilePath isEqual:[NSNull null]]) {
                NSData *data = [NSData dataWithContentsOfFile:artCacheFilePath];
                if (data) {
#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
                    UIImage *artImage = [UIImage imageWithData:data];
#else
                    NSImage *artImage = [[NSImage alloc] initWithData:data];
#endif
                    if (artImage) {
                        CGSize size = CGSizeMake(600, 600);
#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
                        if (@available(iOS 10.0, *)) {
                            artwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:size requestHandler:^UIImage * _Nonnull(CGSize aSize) {
                                return artImage;
                            }];
                        } else {
                            artwork = [[MPMediaItemArtwork alloc] initWithImage:artImage];
                        }
#else
                        artwork = [[MPMediaItemArtwork alloc] initWithBoundsSize:size requestHandler:^NSImage * _Nonnull(CGSize aSize) {
                            return artImage;
                        }];
#endif
                    }
                }
            }
        }
        [self updateNowPlayingInfo];
        result(@{});

    } else if ([@"setPlaybackInfo" isEqualToString:call.method]) {
        result(@{});

    } else if ([@"notifyChildrenChanged" isEqualToString:call.method]) {
        result(@{});

    } else if ([@"androidForceEnableMediaButtons" isEqualToString:call.method]) {
        result(@{});

    } else if ([@"stopService" isEqualToString:call.method]) {
        commandCenter.changePlaybackRateCommand.enabled = NO;
        commandCenter.togglePlayPauseCommand.enabled = NO;
        [commandCenter.togglePlayPauseCommand removeTarget:self action:@selector(togglePlayPause:)];

        [self updateControls];
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
        processingState = ApsIdle;
        actionBits = 0;
        _controlsUpdated = NO;
        startResult = nil;
        commandCenter = nil;
#if TARGET_OS_IPHONE || TARGET_OS_MACCATALYST
        if (@available(iOS 16.0, *)) {
            nowPlayingSession = nil;
            dummyPlayer = nil;
        }
#endif
        result(@{});
    } else {
        result(FlutterMethodNotImplemented);
    }
}

- (MPRemoteCommandHandlerStatus)play:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"play" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)pause:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"pause" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (BOOL)updateNowPlayingField:(NSString *)field value:(id)value {
    if (value == [NSNull null]) value = nil;
    BOOL changed = NO;
    id old = nowPlayingInfo[field];
    if (value == nil && old == nil) {
        return NO;
    } else if (value == nil || old == nil) {
        changed = YES;
    } else if (![value isEqual:old]) {
        changed = YES;
    }
    if (changed) {
        if (value) {
            nowPlayingInfo[field] = value;
        } else {
            [nowPlayingInfo removeObjectForKey:field];
        }
    }
    return changed;
}

- (void)updateNowPlayingInfo {
    BOOL updated = NO;
    if (mediaItem) {
        updated |= [self updateNowPlayingField:MPMediaItemPropertyTitle value:mediaItem[@"title"]];
        updated |= [self updateNowPlayingField:MPMediaItemPropertyAlbumTitle value:mediaItem[@"album"]];
        updated |= [self updateNowPlayingField:MPMediaItemPropertyArtist value:mediaItem[@"artist"]];
        NSNumber *duration = mediaItem[@"duration"];
        if ([duration isEqual:[NSNull null]]) duration = @0;
        updated |= [self updateNowPlayingField:MPMediaItemPropertyPlaybackDuration value:@([duration doubleValue] / 1000.0)];
        if (@available(iOS 3.0, macOS 10.13.2, *)) {
            updated |= [self updateNowPlayingField:MPMediaItemPropertyArtwork value:artwork];
        }
    }

    if (@available(iOS 10.0, macOS 10.12.2, *)) {
        updated |= [self updateNowPlayingField:MPNowPlayingInfoPropertyMediaType value:@(MPNowPlayingInfoMediaTypeAudio)];
    }

    double rate = playing ? speed.doubleValue : 0.0;
    updated |= [self updateNowPlayingField:MPNowPlayingInfoPropertyPlaybackRate value:@(rate)];
    updated |= [self updateNowPlayingField:MPNowPlayingInfoPropertyDefaultPlaybackRate value:@1.0];
    updated |= [self updateNowPlayingField:MPNowPlayingInfoPropertyElapsedPlaybackTime value:@([position doubleValue] / 1000.0)];

    MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
    if (@available(iOS 13.0, macOS 10.12.2, *)) {
        center.playbackState = playing ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
    }

    if (@available(iOS 10.0, macOS 10.12.2, *)) {
        updated |= [self updateNowPlayingField:MPNowPlayingInfoPropertyIsLiveStream value:mediaItem[@"isLive"]];
    }

    if (updated) {
        center.nowPlayingInfo = nowPlayingInfo;
    }
}

- (void)updateControls {
    if (!commandCenter) return;
    for (enum MediaAction action = AStop; action <= ASetSpeed; action++) {
        [self updateControl:action];
    }
    _controlsUpdated = YES;
}

- (void)updateControl:(enum MediaAction)action {
    if (action >= commands.count) return;
    id commandObj = commands[action];
    if ([commandObj isEqual:[NSNull null]]) return;
    MPRemoteCommand *command = (MPRemoteCommand *)commandObj;

    BOOL enable = ((actionBits >> action) & 1);
    if (_controlsUpdated && enable == command.enabled) return;

    command.enabled = enable;

    switch (action) {
        case AStop:
            [commandCenter.stopCommand removeTarget:self action:@selector(stop:)];
            if (enable) [commandCenter.stopCommand addTarget:self action:@selector(stop:)];
            break;
        case APause:
            [commandCenter.pauseCommand removeTarget:self action:@selector(pause:)];
            if (enable) [commandCenter.pauseCommand addTarget:self action:@selector(pause:)];
            break;
        case APlay:
            [commandCenter.playCommand removeTarget:self action:@selector(play:)];
            if (enable) [commandCenter.playCommand addTarget:self action:@selector(play:)];
            break;
        case ARewind:
            if (rewindInterval.integerValue > 0) {
                [commandCenter.skipBackwardCommand removeTarget:self action:@selector(skipBackward:)];
                if (enable) {
                    [commandCenter.skipBackwardCommand addTarget:self action:@selector(skipBackward:)];
                    NSInteger sec = rewindInterval.integerValue / 1000;
                    commandCenter.skipBackwardCommand.preferredIntervals = @[@(sec)];
                }
            }
            break;
        case ASkipToPrevious:
            [commandCenter.previousTrackCommand removeTarget:self action:@selector(previousTrack:)];
            if (enable) [commandCenter.previousTrackCommand addTarget:self action:@selector(previousTrack:)];
            break;
        case ASkipToNext:
            [commandCenter.nextTrackCommand removeTarget:self action:@selector(nextTrack:)];
            if (enable) [commandCenter.nextTrackCommand addTarget:self action:@selector(nextTrack:)];
            break;
        case AFastForward:
            if (fastForwardInterval.integerValue > 0) {
                [commandCenter.skipForwardCommand removeTarget:self action:@selector(skipForward:)];
                if (enable) {
                    [commandCenter.skipForwardCommand addTarget:self action:@selector(skipForward:)];
                    NSInteger sec = fastForwardInterval.integerValue / 1000;
                    commandCenter.skipForwardCommand.preferredIntervals = @[@(sec)];
                }
            }
            break;
        case ASetRating:
            break;
        case ASeekTo:
            if (@available(iOS 9.1, macOS 10.12.2, *)) {
                [commandCenter.changePlaybackPositionCommand removeTarget:self action:@selector(changePlaybackPosition:)];
                if (enable) [commandCenter.changePlaybackPositionCommand addTarget:self action:@selector(changePlaybackPosition:)];
            }
            break;
        case APlayPause:
            break;
        case ASetRepeatMode:
            [commandCenter.changeRepeatModeCommand removeTarget:self action:@selector(changeRepeatMode:)];
            if (enable) [commandCenter.changeRepeatModeCommand addTarget:self action:@selector(changeRepeatMode:)];
            break;
        case ASetShuffleMode:
            [commandCenter.changeShuffleModeCommand removeTarget:self action:@selector(changeShuffleMode:)];
            if (enable) [commandCenter.changeShuffleModeCommand addTarget:self action:@selector(changeShuffleMode:)];
            break;
        case ASeekBackward:
            [commandCenter.seekBackwardCommand removeTarget:self action:@selector(seekBackward:)];
            if (enable) [commandCenter.seekBackwardCommand addTarget:self action:@selector(seekBackward:)];
            break;
        case ASeekForward:
            [commandCenter.seekForwardCommand removeTarget:self action:@selector(seekForward:)];
            if (enable) [commandCenter.seekForwardCommand addTarget:self action:@selector(seekForward:)];
            break;
        case ASetSpeed:
            [commandCenter.changePlaybackRateCommand removeTarget:self action:@selector(changePlaybackRate:)];
            if (enable) [commandCenter.changePlaybackRateCommand addTarget:self action:@selector(changePlaybackRate:)];
            break;
        default:
            break;
    }
}

- (MPRemoteCommandHandlerStatus)togglePlayPause:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"click" arguments:@{@"button": @0}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)stop:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"stop" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)nextTrack:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"skipToNext" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)previousTrack:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"skipToPrevious" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)changePlaybackPosition:(MPChangePlaybackPositionCommandEvent *)event {
    [handlerChannel invokeMethod:@"seek" arguments:@{
        @"position": @((long long)(event.positionTime * 1000000.0))
    }];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)skipForward:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"fastForward" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)skipBackward:(MPRemoteCommandEvent *)event {
    [handlerChannel invokeMethod:@"rewind" arguments:@{}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)seekForward:(MPSeekCommandEvent *)event {
    BOOL begin = event.type == MPSeekCommandEventTypeBeginSeeking;
    [handlerChannel invokeMethod:@"seekForward" arguments:@{@"begin": @(begin)}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)seekBackward:(MPSeekCommandEvent *)event {
    BOOL begin = event.type == MPSeekCommandEventTypeBeginSeeking;
    [handlerChannel invokeMethod:@"seekBackward" arguments:@{@"begin": @(begin)}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)changeRepeatMode:(MPChangeRepeatModeCommandEvent *)event {
    NSInteger modeIndex = 0;
    switch (event.repeatType) {
        case MPRepeatTypeOff: modeIndex = 0; break;
        case MPRepeatTypeOne: modeIndex = 1; break;
        case MPRepeatTypeAll: modeIndex = 2; break;
        default: modeIndex = 0;
    }
    [handlerChannel invokeMethod:@"setRepeatMode" arguments:@{@"repeatMode": @(modeIndex)}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)changePlaybackRate:(MPChangePlaybackRateCommandEvent *)event {
    [handlerChannel invokeMethod:@"setSpeed" arguments:@{@"speed": @(event.playbackRate)}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (MPRemoteCommandHandlerStatus)changeShuffleMode:(MPChangeShuffleModeCommandEvent *)event {
    NSInteger modeIndex = 0;
    switch (event.shuffleType) {
        case MPShuffleTypeOff: modeIndex = 0; break;
        case MPShuffleTypeItems: modeIndex = 1; break;
        case MPShuffleTypeCollections: modeIndex = 2; break;
        default: modeIndex = 0;
    }
    [handlerChannel invokeMethod:@"setShuffleMode" arguments:@{@"shuffleMode": @(modeIndex)}];
    return MPRemoteCommandHandlerStatusSuccess;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
