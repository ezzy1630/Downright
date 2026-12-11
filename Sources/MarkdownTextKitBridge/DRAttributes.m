#import "DRAttributes.h"

NSObject *DRUniqueAttributes(NSDictionary<NSAttributedStringKey, id> *attributes) {
    NSAttributedString *carrier = [[NSAttributedString alloc] initWithString:@" " attributes:attributes];
    return [carrier attributesAtIndex:0 effectiveRange:NULL];
}

void DRSetAttributes(NSObject *attributes, NSMutableAttributedString *string, NSRange range) {
    [string setAttributes:(NSDictionary *)attributes range:range];
}
