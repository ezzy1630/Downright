#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Foundation's own uniqued copy of `attributes`, opaque so that handing it
/// back to `DRSetAttributes` does not bridge it to Swift and back each time.
FOUNDATION_EXPORT NSObject *DRUniqueAttributes(NSDictionary<NSAttributedStringKey, id> *attributes)
    NS_SWIFT_NAME(uniqueAttributes(_:));

FOUNDATION_EXPORT void DRSetAttributes(NSObject *attributes, NSMutableAttributedString *string, NSRange range)
    NS_SWIFT_NAME(setAttributes(_:of:range:));
NS_ASSUME_NONNULL_END
