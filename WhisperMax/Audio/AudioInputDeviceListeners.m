#import "AudioInputDeviceListeners.h"
#import <CoreAudio/CoreAudio.h>

static const AudioObjectPropertyAddress defaultInputAddress = {
    kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};
static const AudioObjectPropertyAddress devicesAddress = {
    kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
};

@implementation AudioInputDeviceListeners {
    dispatch_queue_t _queue;
    AudioObjectPropertyListenerBlock _listener;
    BOOL _observesDefaultInput;
    BOOL _observesDevices;
}

- (instancetype)initWithChangeHandler:(dispatch_block_t)changeHandler {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.whispermax.audio-input-listener", DISPATCH_QUEUE_SERIAL);
        _listener = [^(__unused UInt32 count, __unused const AudioObjectPropertyAddress *addresses) {
            changeHandler();
        } copy];
    }
    return self;
}

- (void)start {
    if (_observesDevices) return;

    if (!_observesDefaultInput) {
        _observesDefaultInput = AudioObjectAddPropertyListenerBlock(
            kAudioObjectSystemObject, &defaultInputAddress, _queue, _listener
        ) == noErr;
        if (!_observesDefaultInput) return;
    }

    _observesDevices = AudioObjectAddPropertyListenerBlock(
        kAudioObjectSystemObject, &devicesAddress, _queue, _listener
    ) == noErr;
    if (!_observesDevices) {
        _observesDefaultInput = AudioObjectRemovePropertyListenerBlock(
            kAudioObjectSystemObject, &defaultInputAddress, _queue, _listener
        ) != noErr;
    }
}

- (void)dealloc {
    if (_observesDefaultInput) {
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &defaultInputAddress, _queue, _listener);
    }
    if (_observesDevices) {
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &devicesAddress, _queue, _listener);
    }
}

@end
