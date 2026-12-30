// Copyright 2026 ACNL recomp iOS port
// Licensed under GPLv2 or any later version

// output.h through a RemoteIO audio unit. cubeb's CoreAudio backend needs the macOS hardware API, which iOS has not.

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <cstring>
#include <utility>
#include "acnl_audio/output.h"
#include "acnl_audio/types.h"
#include "common/logging/log.h"

namespace AcnlAudio {

struct Output::Impl {
    AudioUnit unit = nullptr;
    Fill fill;
    std::function<void()> lost;
    id interruption_observer = nil;
    id reset_observer = nil;

    static OSStatus Render(void* user, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32 frames,
                           AudioBufferList* data) {
        auto* impl = static_cast<Impl*>(user);
        auto* out = static_cast<s16*>(data->mBuffers[0].mData);
        if (impl->fill) {
            impl->fill(out, frames);
        } else {
            std::memset(out, 0, data->mBuffers[0].mDataByteSize);
        }
        return noErr;
    }

    // Ambient: mixes with the user's own audio, follows the silent switch, and does not keep the app running in
    // the background (the host pauses the game there anyway).
    static bool Activate() {
        NSError* error = nil;
        AVAudioSession* session = AVAudioSession.sharedInstance;
        if (![session setCategory:AVAudioSessionCategoryAmbient error:&error] || ![session setActive:YES error:&error]) {
            LOG_ERROR(Audio_Sink, "AVAudioSession: {}", error.localizedDescription.UTF8String);
            return false;
        }
        return true;
    }
};

Output::Output(std::string_view, Fill fill, std::function<void()> lost) : impl(std::make_unique<Impl>()) {
    impl->fill = std::move(fill);
    impl->lost = std::move(lost);
    Impl::Activate();

    AudioComponentDescription desc{};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent component = AudioComponentFindNext(nullptr, &desc);
    if (!component || AudioComponentInstanceNew(component, &impl->unit) != noErr) {
        LOG_CRITICAL(Audio_Sink, "No RemoteIO audio unit");
        impl->unit = nullptr;
        return;
    }

    AudioStreamBasicDescription format{};
    format.mSampleRate = native_sample_rate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel = 16;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 2 * sizeof(s16);
    format.mBytesPerPacket = format.mBytesPerFrame;

    AURenderCallbackStruct callback{&Impl::Render, impl.get()};
    OSStatus status = AudioUnitSetProperty(impl->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                           &format, sizeof(format));
    if (status == noErr) {
        status = AudioUnitSetProperty(impl->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                      &callback, sizeof(callback));
    }
    if (status == noErr) {
        status = AudioUnitInitialize(impl->unit);
    }
    if (status == noErr) {
        status = AudioOutputUnitStart(impl->unit);
    }
    if (status != noErr) {
        LOG_CRITICAL(Audio_Sink, "RemoteIO setup failed ({})", static_cast<int>(status));
        return;
    }
    LOG_INFO(Audio_Sink, "RemoteIO started, {} Hz, session category Ambient", native_sample_rate);

    // A call, Siri or an alarm stops the unit; start it again when the interruption ends. If the media services
    // restart, every audio object is invalid: report the output lost so the sound chip makes a new one.
    Impl* raw = impl.get();
    NSNotificationCenter* center = NSNotificationCenter.defaultCenter;
    impl->interruption_observer = [center
        addObserverForName:AVAudioSessionInterruptionNotification
                    object:AVAudioSession.sharedInstance
                     queue:nil
                usingBlock:^(NSNotification* n) {
                  const auto type = AVAudioSessionInterruptionType(
                      [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue]);
                  if (type == AVAudioSessionInterruptionTypeBegan) {
                      LOG_INFO(Audio_Sink, "audio interruption began");
                      return;
                  }
                  LOG_INFO(Audio_Sink, "audio interruption ended: restarting output");
                  if (Impl::Activate() && raw->unit) {
                      AudioOutputUnitStart(raw->unit);
                  }
                }];
    impl->reset_observer = [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                                               object:AVAudioSession.sharedInstance
                                                queue:nil
                                           usingBlock:^(NSNotification*) {
                                             LOG_WARNING(Audio_Sink, "media services reset: output lost");
                                             if (raw->lost) {
                                                 raw->lost();
                                             }
                                           }];
}

Output::~Output() {
    if (impl->interruption_observer) {
        [NSNotificationCenter.defaultCenter removeObserver:impl->interruption_observer];
    }
    if (impl->reset_observer) {
        [NSNotificationCenter.defaultCenter removeObserver:impl->reset_observer];
    }
    if (impl->unit) {
        AudioOutputUnitStop(impl->unit);
        AudioUnitUninitialize(impl->unit);
        AudioComponentInstanceDispose(impl->unit);
    }
}

std::vector<std::string> ListOutputDevices() {
    return {}; // iOS routes audio itself
}

} // namespace AcnlAudio
