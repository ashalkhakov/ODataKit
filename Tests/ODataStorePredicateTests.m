// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// A filter over a collection of values, or by a distance, in the forms
// FreeCoreData's SQL stores take (ODataStorePredicate): which they are, that
// they select what the predicate they stand for does, and what has none.
// That the stores take them, ODataPredicatePairTests shows over each store.

#import <XCTest/XCTest.h>
#import <ODataKit/ODataKit.h>

@interface ODataStorePredicateTests : XCTestCase
@end

@implementation ODataStorePredicateTests {
  NSEntityDescription *_note;
  ODataPredicateBuilder *_builder;
}

static NSAttributeDescription *OISAttributeNamed(NSString *name, NSAttributeType type, NSString *edm)
{
  NSAttributeDescription *attribute = [[NSAttributeDescription alloc] init];
  attribute.name = name;
  attribute.attributeType = type;
  attribute.optional = YES;
  if (edm) attribute.userInfo = @{ ODataUserInfoType: edm };
  return attribute;
}

// A composite attribute of these elements, all Doubles; nil where this Core
// Data has none (Apple's before macOS 14, FreeCoreData's before it did).
static NSAttributeDescription *OISCompositeNamed(NSString *name, NSArray<NSString *> *elements)
{
  Class composite = NSClassFromString(@"NSCompositeAttributeDescription");
  if (!composite) return nil;
  NSAttributeDescription *attribute = [[composite alloc] init];
  attribute.name = name;
  attribute.optional = YES;
  attribute.userInfo = @{ ODataUserInfoType: @"Edm.GeographyPoint" };
  NSMutableArray *parts = [NSMutableArray array];
  for (NSString *element in elements) [parts addObject:OISAttributeNamed(element, NSDoubleAttributeType, nil)];
  [attribute setValue:parts forKey:@"elements"];
  return attribute;
}

- (void)setUp
{
  [super setUp];
  _note = [[NSEntityDescription alloc] init];
  _note.name = @"Note";
  _note.managedObjectClassName = @"NSManagedObject";
  NSMutableArray *properties = [NSMutableArray arrayWithArray:@[
    OISAttributeNamed(@"title", NSStringAttributeType, nil), OISAttributeNamed(@"tags", NSTransformableAttributeType, @"Collection(Edm.String)"),
    OISAttributeNamed(@"scores", NSTransformableAttributeType, @"Collection(Edm.Int64)"),
    OISAttributeNamed(@"flags", NSTransformableAttributeType, @"Collection(Edm.Boolean)"),
    OISAttributeNamed(@"prices", NSTransformableAttributeType, @"Collection(Edm.Decimal)"),
    OISAttributeNamed(@"place", NSTransformableAttributeType, @"Edm.GeographyPoint") ]];
  NSAttributeDescription *location = OISCompositeNamed(@"location", @[ @"latitude", @"longitude" ]);
  if (location) [properties addObject:location];
  _note.properties = properties;
  NSManagedObjectModel *model = [[NSManagedObjectModel alloc] init];
  model.entities = @[ _note ];
  _builder = [[ODataPredicateBuilder alloc] initWithMapper:[[ODataPropertyMapper alloc] init]];
}

- (NSPredicate *)read:(NSString *)filter
{
  NSError *error = nil;
  ODataExpression *expression = [ODataExpression expressionWithString:filter error:&error];
  NSPredicate *predicate = expression ? [_builder predicateForExpression:expression entity:_note aliases:nil error:&error] : nil;
  XCTAssertNotNil(predicate, @"%@: %@", filter, error);
  return predicate;
}

- (NSPredicate *)stored:(NSString *)filter
{
  NSPredicate *read = [self read:filter];
  return read ? [ODataStorePredicate storePredicateForPredicate:read entity:_note] : nil;
}

- (void)testWhatIsAlreadyAStoresIsLeft
{
  NSPredicate *plain = [self read:@"Title eq 'a' or startswith(Title,'b')"];
  XCTAssertFalse([ODataStorePredicate predicateReadsInsideValues:plain]);
  XCTAssertEqual([ODataStorePredicate storePredicateForPredicate:plain entity:_note], plain);
  XCTAssertTrue([ODataStorePredicate predicateReadsInsideValues:[self read:@"Title eq 'a' or Tags/any()"]]);
}

// The same rows as the predicate they stand for, over every filter a few
// values make, each alone and under not; with no array, an empty one, and
// null elements.
- (void)testTheFormsSelectTheSame
{
  NSArray *tags = @[ @"t eq 'a'", @"t ne 'a'", @"t gt 'a'", @"t le 'a'", @"t in ('a','b')", @"not (t in ('a','b'))", @"startswith(t,'a')",
                     @"not startswith(t,'a')", @"contains(t,'b') or t eq 'a'", @"t ne null", @"t ne null and t ne 'a'", @"t eq 'a' and t ne 'b'",
                     @"not (t eq 'a' or t eq 'b')", @"tolower(t) eq 'a'", @"t eq 'a' or true", @"t eq 'a' and false" ];
  NSArray *scores = @[ @"s gt 2", @"s le 2", @"not (s gt 2)", @"s ge 1 and s lt 3", @"not (s ge 1 and s lt 3)", @"s eq 2 or s eq 3" ];
  NSMutableArray *filters = [NSMutableArray arrayWithArray:@[
    @"Tags/any()", @"not Tags/any()", @"Tags/$count eq 0", @"Tags/$count ne 0", @"Tags/$count ge 2", @"Tags/$count lt 2", @"1 lt Tags/$count",
    @"Tags/$count($filter=$this eq 'a') eq 1", @"Tags/$count($filter=$this ne 'a') le 1",
    @"Tags/any(t:t eq 'a') and Scores/any(s:s gt 2)", @"Tags/any(t:t eq 'a') or Title eq 'x'", @"Flags/any(f:f)", @"Flags/all(f:f)", @"Flags/any(f:f eq false)",
  ]];
  for (NSString *body in tags) [filters addObjectsFromArray:@[ [NSString stringWithFormat:@"Tags/any(t:%@)", body], [NSString stringWithFormat:@"Tags/all(t:%@)", body] ]];
  for (NSString *body in scores) [filters addObjectsFromArray:@[ [NSString stringWithFormat:@"Scores/any(s:%@)", body], [NSString stringWithFormat:@"Scores/all(s:%@)", body] ]];
  NSNull *none = [NSNull null];
  NSArray *rows = @[
    @{ @"title": @"x" }, @{ @"tags": @[], @"scores": @[], @"flags": @[] },
    @{ @"tags": @[ @"a" ], @"scores": @[ @2 ], @"flags": @[ @YES ] }, @{ @"tags": @[ @"a", @"b" ], @"scores": @[ @1, @2, @3 ], @"flags": @[ @YES, @NO ] },
    @{ @"tags": @[ @"A", @"abc" ], @"scores": @[ @5 ], @"flags": @[ @NO ] }, @{ @"tags": @[ @"c", @"c", @"c" ], @"scores": @[ @-1, @9 ] },
    @{ @"tags": @[ none ], @"scores": @[ none ], @"flags": @[ none ] }, @{ @"tags": @[ @"a", none ], @"scores": @[ none, @2 ], @"flags": @[ @YES, none ] },
  ];
  for (NSString *each in filters) {
    for (NSString *filter in @[ each, [NSString stringWithFormat:@"not (%@)", each] ]) {
      NSPredicate *read = [self read:filter], *stored = [self stored:filter];
      XCTAssertNotNil(stored, @"%@ has no form: %@", filter, read);
      if (!stored) continue;
      XCTAssertFalse([ODataStorePredicate predicateReadsInsideValues:stored], @"%@", stored);
      // ALL over a null element raises on Apple: the stores' alone to evaluate.
      BOOL all = [stored.predicateFormat rangeOfString:@"ALL "].location != NSNotFound;
      for (NSUInteger i = 0; i < (all ? rows.count - 2 : rows.count); i++) {
        XCTAssertEqual([stored evaluateWithObject:rows[i]], [read evaluateWithObject:rows[i]], @"%@ of %@: %@ as %@", filter, rows[i], read, stored);
      }
    }
  }
}

// An element that is null is told apart without a comparison with nil,
// which the stores do not translate.
- (void)testNoElementIsComparedWithNil
{
  for (NSString *filter in @[ @"Tags/any(t:t eq null)", @"Tags/all(t:t ne null)", @"Tags/any(t:t ne null)", @"Scores/all(s:s ge 5)",
                              @"Scores/any(s:not (s ge 5))", @"Flags/all(f:f eq true)", @"Tags/any(t:t in (null,'a'))" ]) {
    NSPredicate *stored = [self stored:filter];
    XCTAssertNotNil(stored, @"%@", filter);
    NSString *format = stored.predicateFormat;
    NSRange variable = [format rangeOfString:@"v0 == nil"], other = [format rangeOfString:@"v0 != nil"];
    XCTAssertTrue(variable.location == NSNotFound && other.location == NSNotFound, @"%@: %@", filter, format);
  }
}

- (void)testWhatHasNoForm
{
  for (NSString *filter in @[ @"Tags/any(t:t eq Title)", @"Tags/$count add 1 eq 2", @"Tags/$count eq 1.5", @"Prices/all(p:p gt 2)",
                              @"Scores/$count($filter=not ($this gt 5)) eq 2",
                              @"geo.distance(Place, geography'SRID=4326;POINT(-122.3 47.6)') lt 5" ]) {
    XCTAssertNil([self stored:filter], @"%@: %@", filter, [self stored:filter]);
  }
  // In part, so not at all.
  XCTAssertNil([self stored:@"Tags/any() or Tags/any(t:t eq Title)"]);
}

#pragma mark Points in a composite attribute

- (void)testDistancesFromACompositePoint
{
  if (!_note.attributesByName[@"location"]) return;
  NSString *here = @"geography'SRID=4326;POINT(-122.3 47.6)'";
  NSDictionary *seattle = @{ @"location": @{ @"latitude": @47.6062, @"longitude": @(-122.3321) } };
  NSArray *nowhere = @[ @{}, @{ @"location": @{ @"latitude": @47.6 } }, @{ @"location": @{ @"latitude": @47.6, @"longitude": [NSNull null] } } ];
  NSString *near = [NSString stringWithFormat:@"geo.distance(Location, %@) lt 5000", here];
  NSString *notFive = [NSString stringWithFormat:@"geo.distance(Location, %@) ne 5", here];
  NSString *more = [NSString stringWithFormat:@"geo.distance(Location, %@) add 5 lt 10", here];
  XCTAssertTrue([[self read:near] evaluateWithObject:seattle]);
  XCTAssertFalse([[self read:near] evaluateWithObject:(@{ @"location": @{ @"latitude": @45.5, @"longitude": @(-122.6) } })]);
  for (NSDictionary *row in nowhere) {
    XCTAssertFalse([[self read:near] evaluateWithObject:row], @"%@", row);
    XCTAssertTrue([[self read:notFive] evaluateWithObject:row], @"%@", row);
    XCTAssertTrue([[self read:@"Location eq null"] evaluateWithObject:row], @"%@", row);
  }
  XCTAssertTrue([[self read:@"Location ne null"] evaluateWithObject:seattle]);
  // Its coordinates are columns: whether there is a point is any store's.
  XCTAssertFalse([ODataStorePredicate predicateReadsInsideValues:[self read:@"Location eq null"]]);

  for (NSString *filter in @[ near, [NSString stringWithFormat:@"5000 gt geo.distance(%@, Location)", here], [NSString stringWithFormat:@"not (%@)", near] ]) {
    NSPredicate *stored = [self stored:filter];
    XCTAssertTrue([stored.predicateFormat containsString:@"cd_distanceToLatitude:longitude:"], @"%@: %@", filter, stored);
    XCTAssertTrue([stored.predicateFormat containsString:@"location.latitude != nil"], @"%@: %@", filter, stored);
  }
  XCTAssertNil([self stored:more], @"arithmetic on a distance");
  XCTAssertNil([self stored:@"geo.distance(Location, Location) lt 10"], @"between two attributes");
}

// GeoJSON to the composite's dictionary and back, through the coder.
- (void)testACompositePointInJSON
{
  NSAttributeDescription *flat = OISCompositeNamed(@"location", @[ @"latitude", @"longitude" ]);
  NSAttributeDescription *high = OISCompositeNamed(@"location", @[ @"latitude", @"longitude", @"altitude" ]);
  if (!flat) return;
  ODataValueCoder *coder = [[ODataValueCoder alloc] init];
  NSDictionary *json = @{ @"type": @"Point", @"coordinates": @[ @(-122.5), @47.5 ] };
  NSDictionary *above = @{ @"type": @"Point", @"coordinates": @[ @(-122.5), @47.5, @15 ] };
  XCTAssertEqualObjects([coder coreDataValueForJSON:json attribute:flat], (@{ @"latitude": @47.5, @"longitude": @(-122.5) }));
  XCTAssertEqualObjects([coder coreDataValueForJSON:above attribute:high], (@{ @"latitude": @47.5, @"longitude": @(-122.5), @"altitude": @15 }));
  XCTAssertEqualObjects([coder JSONForCoreDataValue:(@{ @"latitude": @47.5, @"longitude": @(-122.5), @"altitude": @15 }) attribute:high], above);
  XCTAssertEqualObjects([coder JSONForCoreDataValue:@{ @"latitude": @47.5 } attribute:flat], [NSNull null], @"half a point is none");
  XCTAssertEqualObjects([coder coreDataValueForJSON:[NSNull null] attribute:flat], [NSNull null]);
  XCTAssertNil([coder coreDataValueForJSON:(@{ @"type": @"Point", @"coordinates": @[ @1 ] }) attribute:flat]);
  XCTAssertEqualObjects([coder literalForValue:(@{ @"latitude": @47.5, @"longitude": @(-122.5) }) attribute:flat], @"geography'SRID=4326;POINT(-122.5 47.5)'");
  // An altitude with nowhere to go: left out, and refused where values are checked.
  XCTAssertEqualObjects([coder coreDataValueForJSON:above attribute:flat], (@{ @"latitude": @47.5, @"longitude": @(-122.5) }));
  coder.checksElements = YES;
  XCTAssertNil([coder coreDataValueForJSON:above attribute:flat]);
  XCTAssertNotNil([coder coreDataValueForJSON:above attribute:high]);
}

@end
