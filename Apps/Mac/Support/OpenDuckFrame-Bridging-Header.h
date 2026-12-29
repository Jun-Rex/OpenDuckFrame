#ifndef OpenDuckFrame_Bridging_Header_h
#define OpenDuckFrame_Bridging_Header_h

#import "SPPlayerCore.h"
#import "SPPlaylistPoster.h"
#import "SPCaptionAudioReader.h"
#import "SPCaptionSubtitleReader.h"
#import "SPLiveProcessor.h"
#import "SPGameBenchmark.h"
#import "SPFRCEngine.h"
#import "SPAppleLowLatencySR.h"
#import "SPAppleVideoSR.h"
#import "SPArtCNNSR.h"
#import "SPAnime4K.h"
#import "SPRealCUGAN.h"
#import "SPArtCNNSR.h"
#import "SPDistilDRBA.h"
#import "SPFileRifeEngine.h"
#import "SPFileLowLatencyEngine.h"
#import "SPFileDistilEngine.h"
#import "Offline/SPOfflineRender.h"

#ifdef __cplusplus
extern "C"
#endif
void SPPrewarmMetalDevice(void);

#ifdef __cplusplus
extern "C"
#endif
void SPPrewarmVideoDecoders(void);

#endif
