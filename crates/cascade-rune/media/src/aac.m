#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

// Fixed paired-dictation profile. The peer can supply raw packets only.
static AVAudioFormat *pcm(void) {
    return [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                             sampleRate:16000 channels:1 interleaved:NO];
}
static AVAudioFormat *aac(void) {
    return [[AVAudioFormat alloc] initWithSettings:@{
        AVFormatIDKey:@(kAudioFormatMPEG4AAC), AVSampleRateKey:@16000,
        AVNumberOfChannelsKey:@1, AVEncoderBitRateKey:@24000
    }];
}
void *cascade_aac_start(void) {
    @autoreleasepool {
        return (__bridge_retained void *)[[AVAudioConverter alloc] initFromFormat:aac() toFormat:pcm()];
    }
}
void cascade_aac_end(void *decoder) {
    @autoreleasepool { (void)CFBridgingRelease(decoder); }
}
// Decode just enough to find the pauses. No decoded samples leave this call.
float cascade_aac_rms(void *decoder, const unsigned char *data, unsigned size) {
    @autoreleasepool {
        if (!size || size > 768) return -1;
        AVAudioConverter *converter = (__bridge AVAudioConverter *)decoder;
        AVAudioCompressedBuffer *packet = [[AVAudioCompressedBuffer alloc]
            initWithFormat:converter.inputFormat packetCapacity:1 maximumPacketSize:768];
        AVAudioPCMBuffer *samples = [[AVAudioPCMBuffer alloc]
            initWithPCMFormat:converter.outputFormat frameCapacity:1024];
        if (!packet || !samples || !packet.packetDescriptions || !samples.int16ChannelData) return -1;
        memcpy(packet.data, data, size);
        packet.packetCount = 1;
        packet.byteLength = size;
        *packet.packetDescriptions = (AudioStreamPacketDescription){0, 0, size};
        __block BOOL used = NO;
        NSError *error = nil;
        AVAudioConverterOutputStatus status = [converter convertToBuffer:samples error:&error
            withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount count, AVAudioConverterInputStatus *result) {
                (void)count;
                if (used) {
                    *result = AVAudioConverterInputStatus_NoDataNow;
                    return nil;
                }
                used = YES;
                *result = AVAudioConverterInputStatus_HaveData;
                return packet;
            }];
        if (error || !used || status != AVAudioConverterOutputStatus_HaveData || samples.frameLength != 1024) return -1;
        const int16_t *values = samples.int16ChannelData[0];
        double sum = 0;
        for (int i = 0; i < 1024; ++i) {
            double unit = values[i] / 32768.;
            sum += unit * unit;
        }
        return (float)sqrt(sum / 1024.);
    }
}
// Mux the original AAC packets losslessly. Generate the M4A cookie locally.
bool cascade_aac_file(const char *path, const unsigned char *const *data, const uint32_t *sizes, unsigned count) {
    @autoreleasepool {
        AVAudioConverter *converter = [[AVAudioConverter alloc] initFromFormat:pcm() toFormat:aac()];
        if (!converter) return false;
        converter.bitRateStrategy = AVAudioBitRateStrategy_Constant;
        converter.bitRate = 24000;
        NSData *cookie = converter.magicCookie;
        if (!cookie.length || !count || count > 320) return false;
        AudioStreamBasicDescription format = *converter.outputFormat.streamDescription;
        format.mFramesPerPacket = 1024;
        format.mFormatFlags = kMPEG4Object_AAC_LC;
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        AudioFileID file = NULL;
        if (AudioFileCreateWithURL((__bridge CFURLRef)url, kAudioFileM4AType, &format, 0, &file) != noErr || !file)
            return false;
        BOOL ok = AudioFileSetProperty(file, kAudioFilePropertyMagicCookieData, (UInt32)cookie.length, cookie.bytes) == noErr;
        for (unsigned i = 0; ok && i < count; ++i) {
            UInt32 length = sizes[i], n = 1;
            AudioStreamPacketDescription info = {0, 0, length};
            ok = length > 0 && length <= 768 && AudioFileWritePackets(file, false, length, &info, i, &n, data[i]) == noErr && n == 1;
        }
        if (AudioFileClose(file) != noErr) ok = NO;
        if (!ok) [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        return ok;
    }
}
