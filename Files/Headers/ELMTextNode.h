#import "ASDisplayNode.h"

// Reverse-engineered ELM text node (YouTube's Elements framework).
// Really an ASTextNode subclass; only the members YouMod uses are declared.
@interface ELMTextNode : ASDisplayNode
@property (atomic, copy, readwrite) NSAttributedString *attributedText;
@end
