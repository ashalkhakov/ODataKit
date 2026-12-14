// Values between Core Data and OData: JSON both ways, and URL literals.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// OASIS OData 4.01 JSON Format section 7.1 (primitive values), section 3.2
// (IEEE754Compatible), Part 2 section 5.1.1.14 and the ABNF (literals).

#import <XCTest/XCTest.h>
#import "OISCatalogModel.h"
#include <math.h>

@interface ODataValueTests : XCTestCase
@end

@implementation ODataValueTests {
  ODataValueCoder *_coder;
}

- (void)setUp
{
  [super setUp];
  _coder = [[ODataValueCoder alloc] init];
  _coder.IEEE754Compatible = YES;
}

- (NSAttributeDescription *)attribute:(NSAttributeType)type edm:(NSString *)edm
{
  NSAttributeDescription *attr = [[NSAttributeDescription alloc] init];
  attr.name = @"value";
  attr.attributeType = type;
  if (edm) attr.userInfo = @{ ODataUserInfoType: edm };
  return attr;
}

- (NSDate *)date:(NSString *)iso
{
  NSDate *date = ODataDateFromString(iso);
  XCTAssertNotNil(date, @"%@", iso);
  return date;
}

#pragma mark - Dates

- (void)testDateTimeOffsetReadsFractionsAndOffsets
{
  NSDate *utc = [self date:@"2024-03-01T12:34:56Z"];
  XCTAssertEqualObjects(ODataDateTimeOffsetString(utc), @"2024-03-01T12:34:56Z");
  // Seven fractional digits and an offset, as .NET services write them.
  NSDate *offset = [self date:@"2024-03-01T14:34:56.1234567+02:00"];
  XCTAssertEqualWithAccuracy(offset.timeIntervalSince1970 - utc.timeIntervalSince1970, 0.1234567, 1e-6);
  XCTAssertEqualObjects(ODataDateTimeOffsetString(offset), @"2024-03-01T12:34:56.123457Z");
  XCTAssertEqualObjects(ODataDateTimeOffsetString([self date:@"2024-03-01T07:04:56-05:30"]), @"2024-03-01T12:34:56Z");
  // Minutes only: seconds are optional in dateTimeOffsetValue.
  XCTAssertEqualObjects(ODataDateTimeOffsetString([self date:@"2024-03-01T12:34Z"]), @"2024-03-01T12:34:00Z");
}

- (void)testDateTimeOffsetRejectsWhatIsNotOne
{
  for (NSString *bad in @[ @"", @"2024-13-01", @"2024-03-01T25:00:00Z", @"2024-03-01T12:34:56", @"yesterday", @"2024-03-01T12:34:56Zjunk" ]) {
    XCTAssertNil(ODataDateFromString(bad), @"%@", bad);
  }
}

- (void)testDatesBeforeTheEpochAndLeapDays
{
  XCTAssertEqualObjects(ODataDateTimeOffsetString([self date:@"1948-12-08T00:00:00Z"]), @"1948-12-08T00:00:00Z");
  XCTAssertEqualObjects(ODataDateString([self date:@"2000-02-29"]), @"2000-02-29");
  XCTAssertEqualObjects(ODataDateString([self date:@"0001-01-01"]), @"0001-01-01");
}

- (void)testDateAttributeCanHoldAnEdmDate
{
  NSAttributeDescription *day = [self attribute:NSDateAttributeType edm:@"Edm.Date"];
  NSDate *date = [_coder coreDataValueForJSON:@"2024-03-01" attribute:day];
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:date attribute:day], @"2024-03-01");
  XCTAssertEqualObjects([_coder literalForValue:date attribute:day], @"2024-03-01");
  NSAttributeDescription *instant = [self attribute:NSDateAttributeType edm:nil];
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:date attribute:instant], @"2024-03-01T00:00:00Z");
  XCTAssertEqualObjects([_coder literalForValue:date attribute:instant], @"2024-03-01T00:00:00Z");
}

- (void)testUnparseableDateIsNoValue
{
  XCTAssertNil([_coder coreDataValueForJSON:@"not a date" attribute:[self attribute:NSDateAttributeType edm:nil]]);
}

#pragma mark - Numbers

- (void)testInt64KeepsEveryDigit
{
  NSAttributeDescription *attr = [self attribute:NSInteger64AttributeType edm:nil];
  // TripPin's Concurrency: past 2^53, so a double would round it.
  NSNumber *n = [_coder coreDataValueForJSON:@"639260022539945567" attribute:attr];
  XCTAssertEqual(n.longLongValue, 639260022539945567LL);
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:n attribute:attr], @"639260022539945567");
  XCTAssertEqualObjects([_coder literalForValue:n attribute:attr], @"639260022539945567");
  _coder.IEEE754Compatible = NO;
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:n attribute:attr], @639260022539945567LL);
  XCTAssertEqual([[_coder coreDataValueForJSON:@42 attribute:attr] longLongValue], 42LL);
}

- (void)testDecimalKeepsEveryDigit
{
  NSAttributeDescription *attr = [self attribute:NSDecimalAttributeType edm:nil];
  NSDecimalNumber *d = [_coder coreDataValueForJSON:@"12345678901234567890.123456789" attribute:attr];
  XCTAssertEqualObjects(d, [NSDecimalNumber decimalNumberWithString:@"12345678901234567890.123456789"]);
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:d attribute:attr], @"12345678901234567890.123456789");
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"32.3800" attribute:attr], [NSDecimalNumber decimalNumberWithString:@"32.38"]);
  // No exponent in a literal, however small.
  NSDecimalNumber *tiny = [NSDecimalNumber decimalNumberWithString:@"0.0000000001"];
  XCTAssertEqualObjects([_coder literalForValue:tiny attribute:attr], @"0.0000000001");
  XCTAssertEqualObjects([_coder literalForValue:@20 attribute:attr], @"20");
  NSDecimalNumber *negative = [NSDecimalNumber decimalNumberWithString:@"-0.000123"];
  XCTAssertEqualObjects([_coder literalForValue:negative attribute:attr], @"-0.000123");
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:[NSDecimalNumber decimalNumberWithString:@"1200000000000000000000"] attribute:attr],
                        @"1200000000000000000000");
}

// A decimal written as a JSON number, which a parser reads as a double:
// the decimal it was written as, not the double's (68.40000000000001).
- (void)testADecimalReadAsADoubleIsTheDecimalWritten
{
  NSAttributeDescription *attr = [self attribute:NSDecimalAttributeType edm:nil];
  NSArray *parsed = [NSJSONSerialization JSONObjectWithData:[@"[68.4, 0.1, 1e-7, 12, -3.25]" dataUsingEncoding:NSUTF8StringEncoding]
                                                    options:0 error:NULL];
  NSArray *written = @[ @"68.4", @"0.1", @"0.0000001", @"12", @"-3.25" ];
  for (NSUInteger i = 0; i < written.count; i++) {
    XCTAssertEqualObjects([_coder coreDataValueForJSON:parsed[i] attribute:attr], [NSDecimalNumber decimalNumberWithString:written[i]]);
  }
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@68.4 attribute:attr], [NSDecimalNumber decimalNumberWithString:@"68.4"]);
}

- (void)testDecimalsMayComeWithAnExponent
{
  // JSON Format 4.01 section 7.1: a service may write 1.5E3 for 1500.
  NSAttributeDescription *attr = [self attribute:NSDecimalAttributeType edm:nil];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"1.5E3" attribute:attr], [NSDecimalNumber decimalNumberWithString:@"1500"]);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"2e-2" attribute:attr], [NSDecimalNumber decimalNumberWithString:@"0.02"]);
}

- (void)testDoubleSpecialValuesAreStrings
{
  NSAttributeDescription *attr = [self attribute:NSDoubleAttributeType edm:nil];
  XCTAssertTrue(isinf([[_coder coreDataValueForJSON:@"INF" attribute:attr] doubleValue]));
  XCTAssertTrue([[_coder coreDataValueForJSON:@"-INF" attribute:attr] doubleValue] < 0);
  XCTAssertTrue(isnan([[_coder coreDataValueForJSON:@"NaN" attribute:attr] doubleValue]));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:@(NAN) attribute:attr], @"NaN");
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:@(-INFINITY) attribute:attr], @"-INF");
  XCTAssertEqualObjects([_coder literalForValue:@(INFINITY) attribute:attr], @"INF");
  XCTAssertEqualObjects([_coder literalForValue:@0.1 attribute:attr], @"0.1");
  // NSJSONSerialization throws on NaN; the body has to be writable.
  NSDictionary *body = @{ @"Value": [_coder JSONForCoreDataValue:@(NAN) attribute:attr] };
  XCTAssertNotNil([NSJSONSerialization dataWithJSONObject:body options:0 error:NULL]);
}

- (void)testBooleanIsAJSONBoolean
{
  NSAttributeDescription *attr = [self attribute:NSBooleanAttributeType edm:nil];
  NSDictionary *body = @{ @"Flag": [_coder JSONForCoreDataValue:@0 attribute:attr] };
  NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:body options:0 error:NULL]
                                         encoding:NSUTF8StringEncoding];
  XCTAssertTrue([json rangeOfString:@"false"].location != NSNotFound, @"%@", json);
  XCTAssertEqualObjects([_coder literalForValue:@1 attribute:attr], @"true");
}

#pragma mark - Geography points

// A value: equal by its coordinates, archived securely, and through its
// transformer, which a model names with no code to register it.
- (void)testAPointIsAValue
{
  ODataGeographyPoint *seattle = [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321];
  ODataGeographyPoint *high = [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321 altitude:@56];
  XCTAssertEqual(seattle.latitude, 47.6062);
  XCTAssertEqual(seattle.longitude, -122.3321);
  XCTAssertNil(seattle.altitude);
  XCTAssertEqualObjects(high.altitude, @56);
  XCTAssertEqualObjects(seattle, [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321]);
  XCTAssertEqual(seattle.hash, [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321].hash);
  XCTAssertNotEqualObjects(seattle, high, @"an altitude tells them apart");
  XCTAssertNotEqualObjects(seattle, [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3322]);
  XCTAssertNotEqualObjects(seattle, @"SRID=4326;POINT(-122.3321 47.6062)");
  XCTAssertEqualObjects([seattle copy], seattle);
  XCTAssertEqual(([NSSet setWithObjects:seattle, [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321], high, nil]).count, 2u);

  for (ODataGeographyPoint *point in @[ seattle, high ]) {
    NSError *error = nil;
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:point requiringSecureCoding:YES error:&error];
    XCTAssertNotNil(archived, @"%@", error);
    XCTAssertEqualObjects([NSKeyedUnarchiver unarchivedObjectOfClass:[ODataGeographyPoint class] fromData:archived error:&error], point, @"%@", error);
  }

  NSValueTransformer *transformer = [NSValueTransformer valueTransformerForName:ODataGeographyPointTransformerName];
  XCTAssertTrue([transformer isKindOfClass:[ODataGeographyPointTransformer class]], @"found by its name: %@", transformer);
  XCTAssertEqualObjects(ODataGeographyPointTransformerName, @"ODataGeographyPointTransformer");
  NSData *data = [transformer transformedValue:high];
  XCTAssertTrue([data isKindOfClass:[NSData class]]);
  XCTAssertEqualObjects([transformer reverseTransformedValue:data], high);
  XCTAssertEqualObjects([transformer reverseTransformedValue:[transformer transformedValue:(@[ seattle, high ])]], (@[ seattle, high ]), @"an array of them too");
  XCTAssertNil([transformer transformedValue:nil]);
  XCTAssertNil([transformer reverseTransformedValue:[NSKeyedArchiver archivedDataWithRootObject:[NSURL URLWithString:@"http://example.test/"] requiringSecureCoding:YES error:NULL]],
               @"nothing but points");
}

// A GeoJSON Point in a payload, well-known text in a URL: longitude first
// in both.
- (void)testAPointInJSONAndInAURL
{
  NSAttributeDescription *location = [self attribute:NSTransformableAttributeType edm:@"Edm.GeographyPoint"];
  ODataGeographyPoint *portland = [ODataGeographyPoint pointWithLatitude:45.5152 longitude:-122.6784];
  ODataGeographyPoint *high = [ODataGeographyPoint pointWithLatitude:45.5152 longitude:-122.6784 altitude:@15.5];
  XCTAssertEqual([_coder edmTypeOfAttribute:location], ODataEdmGeographyPoint);

  XCTAssertEqualObjects([_coder JSONForCoreDataValue:portland attribute:location], (@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152 ] }));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:high attribute:location], (@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152, @15.5 ] }));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:nil attribute:location], [NSNull null]);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152 ] }) attribute:location], portland);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152, @15.5 ] }) attribute:location], high);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152 ],
                                                         @"crs": @{ @"type": @"name", @"properties": @{ @"name": @"EPSG:4326" } } }) attribute:location], portland);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:[NSNull null] attribute:location], [NSNull null]);
  NSArray *none = @[ @"POINT(1 2)", @5, @[ @1, @2 ], @{ @"type": @"LineString", @"coordinates": @[ @[ @1, @2 ], @[ @3, @4 ] ] },
                     @{ @"type": @"Point" }, @{ @"type": @"Point", @"coordinates": @[ @1 ] }, @{ @"type": @"Point", @"coordinates": @[ @1, @2, @3, @4 ] },
                     @{ @"type": @"Point", @"coordinates": @[ @"1", @"2" ] }, @{ @"type": @"Point", @"coordinates": @[ @200, @10 ] },
                     @{ @"type": @"Point", @"coordinates": @[ @10, @95 ] }, @{ @"type": @"Point", @"coordinates": @[ @YES, @NO ] },
                     @{ @"type": @"Point", @"coordinates": @[ @1, @2 ], @"crs": @{ @"type": @"name", @"properties": @{ @"name": @"EPSG:3857" } } } ];
  for (id json in none) XCTAssertNil([_coder coreDataValueForJSON:json attribute:location], @"%@ is no point", json);

  XCTAssertEqualObjects([_coder literalForValue:portland attribute:location], @"geography'SRID=4326;POINT(-122.6784 45.5152)'");
  XCTAssertEqualObjects([_coder literalForValue:high attribute:nil], @"geography'SRID=4326;POINT(-122.6784 45.5152 15.5)'", @"typed by its class");
  XCTAssertEqualObjects(portland.wellKnownText, @"SRID=4326;POINT(-122.6784 45.5152)");
  XCTAssertEqualObjects([ODataGeographyPoint pointWithLatitude:0 longitude:-0.0].wellKnownText, @"SRID=4326;POINT(0 0)");
  XCTAssertEqualObjects([ODataGeographyPoint pointWithLatitude:1e-7 longitude:100].wellKnownText, @"SRID=4326;POINT(100 0.0000001)", @"no exponent");
  NSDictionary *read = @{ @"SRID=4326;POINT(-122.6784 45.5152)": portland, @"srid=4326;point(-122.6784 45.5152)": portland,
                          @"POINT(-122.6784 45.5152)": portland, @"SRID=4326;POINT (-122.6784  45.5152 15.5)": high,
                          @"SRID=4326;POINT Z(-122.6784 45.5152 15.5)": high };
  for (NSString *text in read) XCTAssertEqualObjects([ODataGeographyPoint pointWithWellKnownText:text], read[text], @"%@", text);
  for (NSString *text in @[ @"", @"POINT", @"POINT()", @"POINT(1)", @"POINT(1 2 3 4)", @"POINT(1, 2)", @"SRID=3857;POINT(1 2)", @"POINT(200 10)",
                            @"POINT(10 95)", @"LINESTRING(1 2, 3 4)", @"POINT(1 2) x", @"SRID=4326 POINT(1 2)" ]) {
    XCTAssertNil([ODataGeographyPoint pointWithWellKnownText:text], @"%@ is no point", text);
  }
  XCTAssertEqualObjects([ODataGeographyPoint pointWithWellKnownText:portland.wellKnownText], portland, @"round trip");

  // An array of them, as any collection.
  NSAttributeDescription *route = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.GeographyPoint)"];
  NSArray *json = @[ @{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152 ] }, @{ @"type": @"Point", @"coordinates": @[ @(-122.6784), @45.5152, @15.5 ] } ];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:json attribute:route], (@[ portland, high ]));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:(@[ portland, high ]) attribute:route], json);
}

// The great circle, in metres, on a sphere of the Earth's mean radius.
- (void)testDistanceIsTheGreatCircle
{
  ODataGeographyPoint *origin = [ODataGeographyPoint pointWithLatitude:0 longitude:0];
  XCTAssertEqual([origin distanceToPoint:origin], 0);
  XCTAssertEqualWithAccuracy([origin distanceToPoint:[ODataGeographyPoint pointWithLatitude:0 longitude:1]], 111195.08, 0.01, @"a degree of the equator");
  XCTAssertEqualWithAccuracy([origin distanceToPoint:[ODataGeographyPoint pointWithLatitude:90 longitude:0]], 10007557.22, 0.01, @"to the pole");
  XCTAssertEqualWithAccuracy([origin distanceToPoint:[ODataGeographyPoint pointWithLatitude:0 longitude:180]], 20015114.44, 0.01, @"half way round");
  ODataGeographyPoint *seattle = [ODataGeographyPoint pointWithLatitude:47.6062 longitude:-122.3321];
  ODataGeographyPoint *portland = [ODataGeographyPoint pointWithLatitude:45.5152 longitude:-122.6784 altitude:@15];
  XCTAssertEqualWithAccuracy([seattle distanceToPoint:portland], 234010.84, 0.01);
  XCTAssertEqualWithAccuracy([portland distanceToPoint:seattle], 234010.84, 0.01, @"either way; the altitude takes no part");
  XCTAssertEqualWithAccuracy([[ODataGeographyPoint pointWithLatitude:10 longitude:179.5] distanceToPoint:[ODataGeographyPoint pointWithLatitude:10 longitude:-179.5]],
                             109505.74, 0.01, @"across the date line, the short way");

  // As an expression: a number, nil where there is no point.
  NSExpression *distance = [ODataGeoDistanceExpression expressionForDistanceFromKeyPath:@"location" toPoint:seattle];
  XCTAssertEqualWithAccuracy([[distance expressionValueWithObject:(@{ @"location": portland }) context:nil] doubleValue], 234010.84, 0.01);
  XCTAssertNil([distance expressionValueWithObject:@{ @"location": [NSNull null] } context:nil]);
  XCTAssertNil([distance expressionValueWithObject:@{} context:nil]);
  XCTAssertEqualObjects(distance, [ODataGeoDistanceExpression expressionForDistanceFromKeyPath:@"location" toPoint:seattle]);
  NSArray *places = @[ @{ @"name": @"Portland", @"location": portland }, @{ @"name": @"Seattle", @"location": seattle }, @{ @"name": @"Nowhere" } ];
  NSPredicate *near = [NSComparisonPredicate predicateWithLeftExpression:distance rightExpression:[NSExpression expressionForConstantValue:@1000]
                                                                modifier:NSDirectPredicateModifier type:NSLessThanPredicateOperatorType options:0];
  XCTAssertEqualObjects([[places filteredArrayUsingPredicate:near] valueForKey:@"name"], (@[ @"Seattle" ]));
  NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:distance requiringSecureCoding:YES error:NULL];
  XCTAssertEqualObjects([NSKeyedUnarchiver unarchivedObjectOfClass:[ODataGeoDistanceExpression class] fromData:archived error:NULL], distance);
}

#pragma mark - Everything else

- (void)testDurationIsSecondsInADouble
{
  NSAttributeDescription *attr = [self attribute:NSDoubleAttributeType edm:@"Edm.Duration"];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"P1DT2H3M4.5S" attribute:attr], @93784.5);
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"-PT90S" attribute:attr], @-90.0);
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:@93784.5 attribute:attr], @"PT93784.5S");
  XCTAssertEqualObjects([_coder literalForValue:@90 attribute:attr], @"duration'PT90S'");
  XCTAssertNil([_coder coreDataValueForJSON:@"P1H" attribute:attr], @"hours need the T");
}

- (void)testTimeOfDayAndGuidOnStringsAreUnquoted
{
  NSAttributeDescription *time = [self attribute:NSStringAttributeType edm:@"Edm.TimeOfDay"];
  XCTAssertEqualObjects([_coder literalForValue:@"13:20:00" attribute:time], @"13:20:00");
  NSAttributeDescription *guidString = [self attribute:NSStringAttributeType edm:@"Edm.Guid"];
  XCTAssertEqualObjects([_coder literalForValue:@"9d9b2fa0-efbf-490e-a5e3-bac8f7d47354" attribute:guidString],
                        @"9d9b2fa0-efbf-490e-a5e3-bac8f7d47354");
  XCTAssertEqualObjects([_coder literalForValue:@"O'Brien" attribute:[self attribute:NSStringAttributeType edm:nil]], @"'O''Brien'");
}

- (void)testBinaryIsBase64URL
{
  NSAttributeDescription *attr = [self attribute:NSBinaryDataAttributeType edm:nil];
  unsigned char bytes[] = { 0xfb, 0xff, 0xbf, 0x00 };
  NSData *data = [NSData dataWithBytes:bytes length:sizeof bytes];
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:data attribute:attr], @"-_-_AA");
  XCTAssertEqualObjects([_coder literalForValue:data attribute:attr], @"binary'-_-_AA'");
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"-_-_AA" attribute:attr], data);
  // Northwind sends plain, padded base64.
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@"+/+/AA==" attribute:attr], data);
}

- (void)testValuesWithoutAnAttributeAreTypedByClass
{
  XCTAssertEqualObjects([_coder literalForValue:[self date:@"2024-03-01T12:34:56Z"] attribute:nil], @"2024-03-01T12:34:56Z");
  NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:@"9D9B2FA0-EFBF-490E-A5E3-BAC8F7D47354"];
  XCTAssertEqualObjects([_coder literalForValue:uuid attribute:nil], @"9D9B2FA0-EFBF-490E-A5E3-BAC8F7D47354");
  XCTAssertEqualObjects([_coder literalForValue:@YES attribute:nil], @"true");
  XCTAssertEqualObjects([_coder literalForValue:nil attribute:nil], @"null");
}

#pragma mark - Collections

// A collection is never null (CSDL section 7.2.1): an attribute never
// given one is written as the empty collection.
- (void)testACollectionWithNoValueIsEmpty
{
  NSAttributeDescription *tags = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.String)"];
  ODataValueCoder *serving = [[ODataValueCoder alloc] init];
  serving.writesNoCollectionAsEmpty = YES;
  XCTAssertEqualObjects([serving JSONForCoreDataValue:nil attribute:tags], @[]);
  XCTAssertEqualObjects([serving JSONForCoreDataValue:[NSNull null] attribute:tags], @[]);
  XCTAssertEqualObjects([serving JSONForCoreDataValue:(@[ @"a", @"b" ]) attribute:tags], (@[ @"a", @"b" ]));
  XCTAssertEqualObjects([serving JSONForCoreDataValue:nil attribute:[self attribute:NSStringAttributeType edm:nil]], [NSNull null]);
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:nil attribute:tags], [NSNull null], @"a client's coder writes null");
  XCTAssertEqualObjects([_coder coreDataValueForJSON:@[] attribute:tags], @[]);
}

// Elements as an attribute of their type would hold them, both ways.
- (void)testCollectionsOfPrimitiveValues
{
  NSAttributeDescription *scores = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.Int64)"];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@[ @1, @"9007199254740993" ]) attribute:scores], (@[ @1, @9007199254740993LL ]));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:(@[ @1, @9007199254740993LL ]) attribute:scores], (@[ @"1", @"9007199254740993" ]),
                        @"IEEE754Compatible: as strings");
  NSAttributeDescription *dates = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.DateTimeOffset)"];
  NSDate *date = [self date:@"2026-03-04T05:06:07Z"];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@[ @"2026-03-04T05:06:07Z" ]) attribute:dates], (@[ date ]));
  XCTAssertEqualObjects([_coder JSONForCoreDataValue:(@[ date ]) attribute:dates], (@[ @"2026-03-04T05:06:07Z" ]));
  NSAttributeDescription *flags = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.Boolean)"];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@[ @YES, @NO ]) attribute:flags], (@[ @YES, @NO ]));
  NSAttributeDescription *ratios = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.Double)"];
  XCTAssertEqualObjects([_coder coreDataValueForJSON:(@[ @2, @0.25, @"INF" ]) attribute:ratios], (@[ @2.0, @0.25, @(INFINITY) ]));
}

// A coder that checks elements (a service's) reads no collection with an
// element of another type; one that does not (a client's) reads what it
// can of it.
- (void)testCheckedElements
{
  NSDictionary *mistyped = @{ @"Collection(Edm.String)": @[ @[ @"a", @1 ], @[ @YES ], @[ @[ @"a" ] ] ],
                              @"Collection(Edm.Int64)": @[ @[ @"x" ], @[ @1.5 ], @[ @YES ] ],
                              @"Collection(Edm.Double)": @[ @[ @"1.5" ], @[ @NO ] ],
                              @"Collection(Edm.Boolean)": @[ @[ @1 ], @[ @"true" ] ],
                              @"Collection(Edm.DateTimeOffset)": @[ @[ @"yesterday" ], @[ @20260304 ] ] };
  ODataValueCoder *checking = [[ODataValueCoder alloc] init];
  checking.checksElements = YES;
  for (NSString *type in mistyped) {
    NSAttributeDescription *attribute = [self attribute:NSTransformableAttributeType edm:type];
    for (NSArray *json in mistyped[type]) {
      XCTAssertNil([checking coreDataValueForJSON:json attribute:attribute], @"%@: %@", type, json);
      XCTAssertNotNil([_coder coreDataValueForJSON:json attribute:attribute], @"%@: %@", type, json);
    }
    XCTAssertNil([checking coreDataValueForJSON:@"a" attribute:attribute], @"%@: not a collection", type);
    XCTAssertEqualObjects([checking coreDataValueForJSON:(@[ [NSNull null] ]) attribute:attribute], (@[ [NSNull null] ]), @"%@: a null element", type);
  }
  NSAttributeDescription *scores = [self attribute:NSTransformableAttributeType edm:@"Collection(Edm.Int64)"];
  XCTAssertEqualObjects([checking coreDataValueForJSON:(@[ @"12", @3 ]) attribute:scores], (@[ @12, @3 ]), @"an Int64 as a string is one");
}

#pragma mark - Through the translator

- (void)testPredicateLiteralsFollowTheComparedAttribute
{
  NSEntityDescription *entity = [[NSEntityDescription alloc] init];
  entity.name = @"Order";
  NSAttributeDescription *shipped = [self attribute:NSDateAttributeType edm:@"Edm.Date"];
  shipped.name = @"shipped";
  NSAttributeDescription *placed = [self attribute:NSDateAttributeType edm:nil];
  placed.name = @"placed";
  NSAttributeDescription *freight = [self attribute:NSDecimalAttributeType edm:nil];
  freight.name = @"freight";
  entity.properties = @[ shipped, placed, freight ];
  ODataPredicateTranslator *t = [[ODataPredicateTranslator alloc] initWithMapper:[[ODataPropertyMapper alloc] init] entity:entity];
  NSDate *date = [self date:@"2024-03-01T12:00:00Z"];
  NSDecimalNumber *price = [NSDecimalNumber decimalNumberWithString:@"32.38"];
  NSError *error = nil;
  NSString *day = [t translatePredicate:[NSPredicate predicateWithFormat:@"shipped >= %@", date] error:&error];
  NSString *instant = [t translatePredicate:[NSPredicate predicateWithFormat:@"placed < %@", date] error:&error];
  NSString *amount = [t translatePredicate:[NSPredicate predicateWithFormat:@"freight > %@", price] error:&error];
  XCTAssertNil(error, @"%@", error);
  XCTAssertEqualObjects(day, @"Shipped ge 2024-03-01");
  XCTAssertEqualObjects(instant, @"Placed lt 2024-03-01T12:00:00Z");
  XCTAssertEqualObjects(amount, @"Freight gt 32.38");
}

@end
