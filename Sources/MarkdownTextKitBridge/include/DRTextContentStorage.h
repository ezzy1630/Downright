#import <AppKit/AppKit.h>
#import "DRAttributes.h"
#import "DRParagraphIndex.h"

NS_ASSUME_NONNULL_BEGIN

@interface DRTextContentStorage : NSTextContentStorage
- (nullable NSEnumerator<NSTextElement *> *)textElementEnumeratorFromLocation:(nullable id<NSTextLocation>)location
    options:(NSTextContentManagerEnumerationOptions)options
    NS_SWIFT_NAME(makeTextElementEnumerator(from:options:));
@end

NS_ASSUME_NONNULL_END
