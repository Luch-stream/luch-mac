// SPDX-License-Identifier: GPL-3.0-or-later
#import "luch_try.h"

NSError *luch_try(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *e) {
        NSString *why = [NSString stringWithFormat:@"%@: %@", e.name, e.reason ?: @"no reason"];
        return [NSError errorWithDomain:@"LuchObjCException" code:1
                               userInfo:@{NSLocalizedDescriptionKey: why}];
    }
}
