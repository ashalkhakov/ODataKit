// ODataKit — a predicate in the words of a store that reads inside values.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later

#import "ODataStorePredicate.h"
#import "ODataGeographyPoint.h"
#import "OISValuesExpression.h"
#include <float.h>
#include <math.h>

static NSExpression *OISConstant(id value)
{
  return [NSExpression expressionForConstantValue:value];
}

static NSPredicate *OISComparison(NSExpression *left, NSPredicateOperatorType type, NSExpression *right, NSComparisonPredicateOptions options,
                                  NSComparisonPredicateModifier modifier)
{
  return [NSComparisonPredicate predicateWithLeftExpression:left rightExpression:right modifier:modifier type:type options:options];
}

static NSPredicate *OISBoth(NSPredicate *a, NSPredicate *b)
{
  return [NSCompoundPredicate andPredicateWithSubpredicates:@[ a, b ]];
}

static NSPredicate *OISEither(NSPredicate *a, NSPredicate *b)
{
  return [NSCompoundPredicate orPredicateWithSubpredicates:@[ a, b ]];
}

// TRUEPREDICATE or FALSEPREDICATE: 1 or 0; anything else -1.
static NSInteger OISTruthOf(NSPredicate *p)
{
  if ([p isKindOfClass:[NSCompoundPredicate class]] || [p isKindOfClass:[NSComparisonPredicate class]]) return -1;
  NSString *format = p.predicateFormat;
  return [format isEqualToString:@"TRUEPREDICATE"] ? 1 : [format isEqualToString:@"FALSEPREDICATE"] ? 0 : -1;
}

static BOOL OISIsNone(id value)
{
  return !value || value == [NSNull null];
}

// The operator of a comparison with its sides swapped; NO for one that
// cannot be.
static BOOL OISSwapOperator(NSPredicateOperatorType *type)
{
  switch (*type) {
    case NSLessThanPredicateOperatorType: *type = NSGreaterThanPredicateOperatorType; return YES;
    case NSLessThanOrEqualToPredicateOperatorType: *type = NSGreaterThanOrEqualToPredicateOperatorType; return YES;
    case NSGreaterThanPredicateOperatorType: *type = NSLessThanPredicateOperatorType; return YES;
    case NSGreaterThanOrEqualToPredicateOperatorType: *type = NSLessThanOrEqualToPredicateOperatorType; return YES;
    case NSEqualToPredicateOperatorType:
    case NSNotEqualToPredicateOperatorType: return YES;
    default: return NO;
  }
}

// The operator that holds, of two values that are there, where this one
// does not; NO for one that has none.
static BOOL OISNegateOperator(NSPredicateOperatorType *type)
{
  switch (*type) {
    case NSLessThanPredicateOperatorType: *type = NSGreaterThanOrEqualToPredicateOperatorType; return YES;
    case NSLessThanOrEqualToPredicateOperatorType: *type = NSGreaterThanPredicateOperatorType; return YES;
    case NSGreaterThanPredicateOperatorType: *type = NSLessThanOrEqualToPredicateOperatorType; return YES;
    case NSGreaterThanOrEqualToPredicateOperatorType: *type = NSLessThanPredicateOperatorType; return YES;
    case NSEqualToPredicateOperatorType: *type = NSNotEqualToPredicateOperatorType; return YES;
    case NSNotEqualToPredicateOperatorType: *type = NSEqualToPredicateOperatorType; return YES;
    default: return NO;
  }
}

static BOOL OISIsOrder(NSPredicateOperatorType type)
{
  NSPredicateOperatorType swapped = type;
  return OISSwapOperator(&swapped);
}

// A count compared with n: does it hold?
static BOOL OISCountHolds(long long count, NSPredicateOperatorType type, long long n)
{
  switch (type) {
    case NSLessThanPredicateOperatorType: return count < n;
    case NSLessThanOrEqualToPredicateOperatorType: return count <= n;
    case NSGreaterThanPredicateOperatorType: return count > n;
    case NSGreaterThanOrEqualToPredicateOperatorType: return count >= n;
    case NSNotEqualToPredicateOperatorType: return count != n;
    default: return count == n;
  }
}

static NSString *OISWordOf(NSPredicateOperatorType type)
{
  switch (type) {
    case NSLessThanPredicateOperatorType: return @"<";
    case NSLessThanOrEqualToPredicateOperatorType: return @"<=";
    case NSGreaterThanPredicateOperatorType: return @">";
    case NSGreaterThanOrEqualToPredicateOperatorType: return @">=";
    case NSEqualToPredicateOperatorType: return @"==";
    case NSNotEqualToPredicateOperatorType: return @"!=";
    case NSInPredicateOperatorType: return @"IN";
    case NSBeginsWithPredicateOperatorType: return @"BEGINSWITH";
    case NSEndsWithPredicateOperatorType: return @"ENDSWITH";
    case NSContainsPredicateOperatorType: return @"CONTAINS";
    case NSLikePredicateOperatorType: return @"LIKE";
    case NSMatchesPredicateOperatorType: return @"MATCHES";
    default: return nil;
  }
}

#pragma mark - The elements of a collection

// One element's test, $v's: what a SUBQUERY over a collection of values
// asks of each. An element is null or it is there. The stores translate no
// comparison with nil, so the two are told apart here: the test of one
// that is there, in comparisons with no nil and no NOT around them; and
// whether a null one passes.
@interface OISElementTest : NSObject
+ (instancetype)testOf:(NSPredicate *)predicate variable:(NSString *)variable elementType:(NSString *)elementType;
// Of an element that is there; nil when the stores have no form of it.
- (NSPredicate *)test;
- (BOOL)nullPasses;
// Whether a null one passes test: in the stores, only != holds for it.
- (BOOL)nullPassesTest;
// An element is there: what every value of the type is, and null is not;
// nil for a type with no such test.
- (NSPredicate *)isThere;
// Of the whole array: all of its elements are.
- (NSPredicate *)allAreThereIn:(NSString *)keyPath;
@end

@implementation OISElementTest {
  NSPredicate *_predicate;
  NSString *_variable;
  NSString *_elementType;
}

+ (instancetype)testOf:(NSPredicate *)predicate variable:(NSString *)variable elementType:(NSString *)elementType
{
  OISElementTest *test = [[self alloc] init];
  test->_predicate = predicate;
  test->_variable = variable;
  test->_elementType = elementType;
  return test;
}

// The least value of the type, or all there are: what is compared with it
// is there.
- (id)leastValue
{
  NSDictionary *numbers = @{
    @"Edm.Byte": @0, @"Edm.SByte": @(-128), @"Edm.Int16": @(INT16_MIN), @"Edm.Int32": @(INT32_MIN), @"Edm.Int64": @(LLONG_MIN),
    @"Edm.Double": @(-DBL_MAX), @"Edm.Single": @(-FLT_MAX), @"Edm.Duration": @(-DBL_MAX),
  };
  if (numbers[_elementType]) return numbers[_elementType];
  if ([@[ @"Edm.String", @"Edm.Guid", @"Edm.TimeOfDay" ] containsObject:_elementType]) return @"";
  if ([@[ @"Edm.DateTimeOffset", @"Edm.Date" ] containsObject:_elementType]) return [NSDate distantPast];
  return nil;
}

- (NSPredicate *)thereness:(NSExpression *)element modifier:(NSComparisonPredicateModifier)modifier
{
  if ([_elementType isEqualToString:@"Edm.Boolean"]) {
    return OISComparison(element, NSInPredicateOperatorType, OISConstant(@[ @NO, @YES ]), 0, modifier);
  }
  id least = [self leastValue];
  return least ? OISComparison(element, NSGreaterThanOrEqualToPredicateOperatorType, OISConstant(least), 0, modifier) : nil;
}

- (NSPredicate *)isThere
{
  return [self thereness:[NSExpression expressionForVariable:_variable] modifier:NSDirectPredicateModifier];
}

- (NSPredicate *)allAreThereIn:(NSString *)keyPath
{
  return [self thereness:[NSExpression expressionForKeyPath:keyPath] modifier:NSAllPredicateModifier];
}

// A comparison of the element with a constant; nil for anything else.
- (NSComparisonPredicate *)comparisonIn:(NSPredicate *)p
{
  if (![p isKindOfClass:[NSComparisonPredicate class]]) return nil;
  NSComparisonPredicate *c = (NSComparisonPredicate *)p;
  if (c.comparisonPredicateModifier != NSDirectPredicateModifier || (c.options & ~(NSComparisonPredicateOptions)NSCaseInsensitivePredicateOption)) return nil;
  if (!OISWordOf(c.predicateOperatorType)) return nil;
  if (c.leftExpression.expressionType != NSVariableExpressionType || ![c.leftExpression.variable isEqualToString:_variable]) return nil;
  if (c.rightExpression.expressionType != NSConstantValueExpressionType) return nil;
  if (c.predicateOperatorType == NSInPredicateOperatorType && ![c.rightExpression.constantValue isKindOfClass:[NSArray class]]) return nil;
  return c;
}

- (NSPredicate *)test
{
  return [self test:_predicate negated:NO];
}

// p of an element that is there, or where it does not hold of one: the
// NOTs taken into the comparisons.
- (NSPredicate *)test:(NSPredicate *)p negated:(BOOL)negated
{
  NSInteger truth = OISTruthOf(p);
  if (truth >= 0) return [NSPredicate predicateWithValue:(truth == 1) != negated];
  if ([p isKindOfClass:[NSCompoundPredicate class]]) {
    NSCompoundPredicate *compound = (NSCompoundPredicate *)p;
    if (compound.compoundPredicateType == NSNotPredicateType) return [self test:compound.subpredicates.firstObject negated:!negated];
    BOOL and = (compound.compoundPredicateType == NSAndPredicateType) != negated;
    NSMutableArray *parts = [NSMutableArray array];
    NSPredicate *decided = nil;
    for (NSPredicate *sub in compound.subpredicates) {
      NSPredicate *part = [self test:sub negated:negated];
      if (!part) return nil;
      NSInteger known = OISTruthOf(part);
      if (known == (and ? 0 : 1)) decided = part;
      if (known < 0) [parts addObject:part];
    }
    if (decided) return decided;
    if (!parts.count) return [NSPredicate predicateWithValue:and];
    if (parts.count == 1) return parts.firstObject;
    return and ? [NSCompoundPredicate andPredicateWithSubpredicates:parts] : [NSCompoundPredicate orPredicateWithSubpredicates:parts];
  }
  NSComparisonPredicate *c = [self comparisonIn:p];
  if (!c) return nil;
  NSPredicateOperatorType type = c.predicateOperatorType;
  id constant = c.rightExpression.constantValue;
  if (type == NSInPredicateOperatorType) {
    NSMutableArray *values = [NSMutableArray array];
    for (id value in constant) if (!OISIsNone(value)) [values addObject:value];
    if (!values.count) return [NSPredicate predicateWithValue:negated];
    if (!negated) return OISComparison(c.leftExpression, type, OISConstant(values), c.options, NSDirectPredicateModifier);
    NSMutableArray *others = [NSMutableArray array];
    for (id value in values) {
      [others addObject:OISComparison(c.leftExpression, NSNotEqualToPredicateOperatorType, OISConstant(value), c.options, NSDirectPredicateModifier)];
    }
    return others.count == 1 ? others.firstObject : [NSCompoundPredicate andPredicateWithSubpredicates:others];
  }
  if (OISIsNone(constant)) {
    if (type != NSEqualToPredicateOperatorType && type != NSNotEqualToPredicateOperatorType) return [NSPredicate predicateWithValue:negated];
    return [NSPredicate predicateWithValue:(type == NSNotEqualToPredicateOperatorType) != negated];
  }
  if (!negated) return p;
  if (OISNegateOperator(&type)) return OISComparison(c.leftExpression, type, c.rightExpression, c.options, NSDirectPredicateModifier);
  // NOT a pattern: which a null element would pass in memory, and not in SQL.
  NSPredicate *there = [self isThere];
  return there ? OISBoth(there, [NSCompoundPredicate notPredicateWithSubpredicate:p]) : nil;
}

- (BOOL)nullPasses
{
  return [self nullPasses:_predicate];
}

// As the builder's predicate is evaluated: equal to nil, and to nothing
// else.
- (BOOL)nullPasses:(NSPredicate *)p
{
  NSInteger truth = OISTruthOf(p);
  if (truth >= 0) return truth == 1;
  if ([p isKindOfClass:[NSCompoundPredicate class]]) {
    NSCompoundPredicate *compound = (NSCompoundPredicate *)p;
    if (compound.compoundPredicateType == NSNotPredicateType) return ![self nullPasses:compound.subpredicates.firstObject];
    BOOL and = compound.compoundPredicateType == NSAndPredicateType;
    for (NSPredicate *sub in compound.subpredicates) {
      if ([self nullPasses:sub] != and) return !and;
    }
    return and;
  }
  NSComparisonPredicate *c = (NSComparisonPredicate *)p;
  id constant = c.rightExpression.constantValue;
  switch (c.predicateOperatorType) {
    case NSEqualToPredicateOperatorType: return OISIsNone(constant);
    case NSNotEqualToPredicateOperatorType: return !OISIsNone(constant);
    case NSInPredicateOperatorType: return [constant containsObject:[NSNull null]];
    default: return NO;
  }
}

- (BOOL)nullPassesTest
{
  return [self nullPassesTest:[self test]];
}

- (BOOL)nullPassesTest:(NSPredicate *)p
{
  NSInteger truth = OISTruthOf(p);
  if (truth >= 0) return truth == 1;
  if ([p isKindOfClass:[NSCompoundPredicate class]]) {
    NSCompoundPredicate *compound = (NSCompoundPredicate *)p;
    if (compound.compoundPredicateType == NSNotPredicateType) return NO;  // NOT unknown is unknown
    BOOL and = compound.compoundPredicateType == NSAndPredicateType;
    for (NSPredicate *sub in compound.subpredicates) {
      if ([self nullPassesTest:sub] != and) return !and;
    }
    return and;
  }
  return ((NSComparisonPredicate *)p).predicateOperatorType == NSNotEqualToPredicateOperatorType;
}

@end

#pragma mark - The predicate

@interface ODataStorePredicate ()
@property (nonatomic, strong) NSEntityDescription *entity;
@end

@implementation ODataStorePredicate

+ (BOOL)expressionReadsInsideValues:(NSExpression *)e
{
  if (![e isKindOfClass:[NSExpression class]]) return NO;
  if ([e isKindOfClass:[OISValuesExpression class]] || [e isKindOfClass:[ODataGeoDistanceExpression class]]) return YES;
  if (e.expressionType == NSSubqueryExpressionType) {
    return [self expressionReadsInsideValues:e.collection] || [self predicateReadsInsideValues:e.predicate];
  }
  if (e.expressionType == NSFunctionExpressionType) {
    for (NSExpression *argument in e.arguments) {
      if ([self expressionReadsInsideValues:argument]) return YES;
    }
  }
  return NO;
}

+ (BOOL)predicateReadsInsideValues:(NSPredicate *)predicate
{
  if ([predicate isKindOfClass:[NSCompoundPredicate class]]) {
    for (NSPredicate *sub in ((NSCompoundPredicate *)predicate).subpredicates) {
      if ([self predicateReadsInsideValues:sub]) return YES;
    }
    return NO;
  }
  if (![predicate isKindOfClass:[NSComparisonPredicate class]]) return NO;
  NSComparisonPredicate *comparison = (NSComparisonPredicate *)predicate;
  return [self expressionReadsInsideValues:comparison.leftExpression] || [self expressionReadsInsideValues:comparison.rightExpression];
}

+ (NSPredicate *)storePredicateForPredicate:(NSPredicate *)predicate entity:(NSEntityDescription *)entity
{
  ODataStorePredicate *writer = [[self alloc] init];
  writer.entity = entity;
  return [writer predicate:predicate];
}

- (NSPredicate *)predicate:(NSPredicate *)p
{
  if (![ODataStorePredicate predicateReadsInsideValues:p]) return p;
  if ([p isKindOfClass:[NSCompoundPredicate class]]) {
    NSCompoundPredicate *compound = (NSCompoundPredicate *)p;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSPredicate *sub in compound.subpredicates) {
      NSPredicate *part = [self predicate:sub];
      if (!part) return nil;
      [parts addObject:part];
    }
    return [[NSCompoundPredicate alloc] initWithType:compound.compoundPredicateType subpredicates:parts];
  }
  NSComparisonPredicate *c = (NSComparisonPredicate *)p;
  NSExpression *asked = c.leftExpression, *with = c.rightExpression;
  NSPredicateOperatorType type = c.predicateOperatorType;
  if (c.comparisonPredicateModifier != NSDirectPredicateModifier || c.options || !OISIsOrder(type)) return nil;
  if (asked.expressionType == NSConstantValueExpressionType) {
    NSExpression *swap = asked;
    asked = with;
    with = swap;
    OISSwapOperator(&type);
  }
  if (with.expressionType != NSConstantValueExpressionType) return nil;
  if ([asked isKindOfClass:[ODataGeoDistanceExpression class]]) return [self distance:asked type:type value:with.constantValue];
  if (asked.expressionType == NSFunctionExpressionType && [asked.function isEqualToString:@"count:"] && asked.arguments.count == 1) {
    return [self countOf:asked.arguments.firstObject type:type value:with.constantValue];
  }
  return nil;
}

#pragma mark Collections of values

// How many elements a collection has, or of them pass a test, compared
// with a number.
- (NSPredicate *)countOf:(NSExpression *)counted type:(NSPredicateOperatorType)type value:(id)value
{
  if (![value isKindOfClass:[NSNumber class]] || [value doubleValue] != floor([value doubleValue]) || fabs([value doubleValue]) > 9e15) return nil;
  long long n = [value longLongValue];
  BOOL subquery = counted.expressionType == NSSubqueryExpressionType;
  OISValuesExpression *values = subquery ? counted.collection : (id)counted;
  if (![values isKindOfClass:[OISValuesExpression class]] || values.source.expressionType != NSKeyPathExpressionType) return nil;
  NSString *keyPath = values.source.keyPath;
  if (!subquery) return [self elementsOf:keyPath passing:nil variable:nil type:type number:n];

  OISElementTest *test = [OISElementTest testOf:counted.predicate variable:counted.variable elementType:values.elementTypeName];
  NSPredicate *there = [test test];
  if (!there) return nil;
  BOOL pass = [test nullPasses], passTest = [test nullPassesTest];
  if (!pass && passTest) {
    // The null ones out: they pass what the store is asked, not the test.
    NSPredicate *isThere = [test isThere];
    if (!isThere) return nil;
    there = OISTruthOf(there) == 1 ? isThere : OISBoth(isThere, there);
  }
  NSPredicate *passing = [self elementsOf:keyPath passing:there variable:counted.variable type:type number:n];
  if (!pass || passTest) return passing;

  // A null one passes the test, which what the store is asked cannot say:
  // asked apart, where it is only whether any does, or none.
  NSPredicate *allThere = [test allAreThereIn:keyPath];
  if (!allThere) return nil;
  BOOL none = OISCountHolds(0, type, n) && !OISCountHolds(1, type, n) && !OISCountHolds(LLONG_MAX, type, n);
  BOOL some = !OISCountHolds(0, type, n) && OISCountHolds(1, type, n) && OISCountHolds(LLONG_MAX, type, n);
  NSExpression *array = [NSExpression expressionForKeyPath:keyPath];
  if (none) {
    return OISBoth(passing, OISEither(OISComparison(array, NSEqualToPredicateOperatorType, OISConstant(nil), 0, NSDirectPredicateModifier), allThere));
  }
  if (some) {
    return OISEither(passing, OISBoth(OISComparison(array, NSNotEqualToPredicateOperatorType, OISConstant(nil), 0, NSDirectPredicateModifier),
                                      [NSCompoundPredicate notPredicateWithSubpredicate:allThere]));
  }
  return nil;
}

// keyPath.@count, or SUBQUERY(keyPath, $v, test).@count, compared with n.
// An attribute with no array has no elements; its count in a store is
// null, not 0, so it is asked for first.
- (NSPredicate *)elementsOf:(NSString *)keyPath passing:(NSPredicate *)test variable:(NSString *)variable
                       type:(NSPredicateOperatorType)type number:(long long)n
{
  BOOL ofNone = OISCountHolds(0, type, n);
  NSExpression *count = nil;
  NSInteger truth = test ? OISTruthOf(test) : 1;
  if (truth == 0) return [NSPredicate predicateWithValue:ofNone];
  if (truth == 1) {
    count = [NSExpression expressionForKeyPath:[keyPath stringByAppendingString:@".@count"]];
  } else {
    // From text: only so is SUBQUERY(...).@count made alike by every Foundation.
    NSMutableArray *values = [NSMutableArray arrayWithObject:keyPath];
    NSString *format = [NSString stringWithFormat:@"SUBQUERY(%%K, $%@, %@).@count == 0", variable, [self formatOf:test values:values]];
    count = ((NSComparisonPredicate *)[NSPredicate predicateWithFormat:format argumentArray:values]).leftExpression;
  }
  NSPredicate *counted = OISComparison(count, type, OISConstant(@(n)), 0, NSDirectPredicateModifier);
  NSExpression *array = [NSExpression expressionForKeyPath:keyPath];
  return ofNone ? OISEither(OISComparison(array, NSEqualToPredicateOperatorType, OISConstant(nil), 0, NSDirectPredicateModifier), counted)
                : OISBoth(OISComparison(array, NSNotEqualToPredicateOperatorType, OISConstant(nil), 0, NSDirectPredicateModifier), counted);
}

// An element's test as a format, its constants apart.
- (NSString *)formatOf:(NSPredicate *)p values:(NSMutableArray *)values
{
  if ([p isKindOfClass:[NSCompoundPredicate class]]) {
    NSCompoundPredicate *compound = (NSCompoundPredicate *)p;
    NSMutableArray *parts = [NSMutableArray array];
    for (NSPredicate *sub in compound.subpredicates) [parts addObject:[NSString stringWithFormat:@"(%@)", [self formatOf:sub values:values]]];
    if (compound.compoundPredicateType == NSNotPredicateType) return [@"NOT " stringByAppendingString:parts.firstObject];
    return [parts componentsJoinedByString:compound.compoundPredicateType == NSAndPredicateType ? @" AND " : @" OR "];
  }
  NSComparisonPredicate *c = (NSComparisonPredicate *)p;
  [values addObject:c.rightExpression.constantValue];
  return [NSString stringWithFormat:@"$%@ %@%@ %%@", c.leftExpression.variable, OISWordOf(c.predicateOperatorType),
                                    c.options & NSCaseInsensitivePredicateOption ? @"[c]" : @""];
}

#pragma mark Distances

+ (NSExpression *)storeExpressionForDistance:(NSExpression *)distance entity:(NSEntityDescription *)entity
{
  if (![distance isKindOfClass:[ODataGeoDistanceExpression class]]) return nil;
  NSExpression *from = ((ODataGeoDistanceExpression *)distance).from, *to = ((ODataGeoDistanceExpression *)distance).to;
  if (from.expressionType == NSConstantValueExpressionType) {
    NSExpression *swap = from;
    from = to;
    to = swap;
  }
  if (from.expressionType != NSKeyPathExpressionType || to.expressionType != NSConstantValueExpressionType) return nil;
  // The entity's own: one reached through a relationship is not measured.
  if (![ODataGeographyPoint isKeptInCompositeAttribute:entity.attributesByName[from.keyPath]]) return nil;
  ODataGeographyPoint *point = to.constantValue;
  if (![point isKindOfClass:[ODataGeographyPoint class]]) return nil;
  // FreeCoreData's CDDistanceExpression(): its name for the function, so
  // that nothing of FreeCoreData's need be linked.
  return [NSExpression expressionForFunction:[NSExpression expressionForKeyPath:from.keyPath]
                                selectorName:@"cd_distanceToLatitude:longitude:"
                                   arguments:@[ OISConstant(@(point.latitude)), OISConstant(@(point.longitude)) ]];
}

- (NSPredicate *)distance:(NSExpression *)distance type:(NSPredicateOperatorType)type value:(id)value
{
  if (!OISIsNone(value) && ![value isKindOfClass:[NSNumber class]]) return nil;
  NSExpression *measured = [ODataStorePredicate storeExpressionForDistance:distance entity:self.entity];
  return measured ? OISComparison(measured, type, OISConstant(OISIsNone(value) ? nil : value), 0, NSDirectPredicateModifier) : nil;
}

@end
