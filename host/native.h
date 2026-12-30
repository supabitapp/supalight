#pragma once
#import <Foundation/Foundation.h>

static inline NSString *sl_text(const uint8_t *bytes, size_t size) {
    return [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
}
