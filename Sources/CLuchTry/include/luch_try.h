// SPDX-License-Identifier: GPL-3.0-or-later
// An Objective-C exception that Swift cannot catch, turned into an error: AVFoundation throws one where Swift sees a
// plain call (AVAudioNode installTap with a format the device refuses aborts the app, LUCH-BR).
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`; returns nil, or the exception it threw as an NSError (domain "LuchObjCException", the reason as its
/// description).
NSError *_Nullable luch_try(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
