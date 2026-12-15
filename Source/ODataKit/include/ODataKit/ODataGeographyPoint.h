// ODataKit — a point on the Earth: Edm.GeographyPoint.
// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// What a Transformable attribute marked OData.type = Edm.GeographyPoint
// holds: a latitude and a longitude in degrees (WGS 84, SRID 4326), and an
// altitude in metres if it has one. A value: it does not change, two with
// the same coordinates are equal, and it archives itself.
//
//   NSAttributeDescription *location = [[NSAttributeDescription alloc] init];
//   location.name = @"location";
//   location.attributeType = NSTransformableAttributeType;
//   location.valueTransformerName = ODataGeographyPointTransformerName;
//   location.userInfo = @{ @"OData.type": @"Edm.GeographyPoint" };
//
//   place.location = [ODataGeographyPoint pointWithLatitude:47.6 longitude:-122.3];
//
// Or a composite attribute (macOS 14, FreeCoreData) marked so
// holds one, as its coordinates: elements latitude and longitude, each a
// Double or a Float, and altitude if the points have one:
//
//   place.location = [ODataGeographyPoint pointWithLatitude:47.6 longitude:-122.3].coordinates;
//
// Each is then a column of its own: FreeCoreData's SQL stores measure
// geo.distance over them, where an archive is read to be measured.
//
// In a payload it is a GeoJSON Point (RFC 7946; JSON Format section 7.1),
// longitude first:
//
//   "Location": { "type": "Point", "coordinates": [ -122.3, 47.6 ] }
//
// and in a URL a literal in well-known text, longitude first too (Part 2
// ABNF, geographyPoint):
//
//   geography'SRID=4326;POINT(-122.3 47.6)'
//
// The transformer, not NSSecureUnarchiveFromData: on Apple that one
// unarchives property-list classes only, and this is none.

#pragma once
#import <Foundation/Foundation.h>
#import "OISCoreData.h"

#ifndef ODATAKIT_EXPORT
#define ODATAKIT_EXPORT FOUNDATION_EXPORT
#endif

NS_ASSUME_NONNULL_BEGIN

@interface ODataGeographyPoint : NSObject <NSSecureCoding, NSCopying>

+ (instancetype)pointWithLatitude:(double)latitude longitude:(double)longitude;
+ (instancetype)pointWithLatitude:(double)latitude longitude:(double)longitude altitude:(nullable NSNumber *)altitude;
- (instancetype)initWithLatitude:(double)latitude longitude:(double)longitude altitude:(nullable NSNumber *)altitude NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// Degrees: north of the equator (-90 to 90), east of Greenwich (-180 to 180).
@property (nonatomic, readonly) double latitude;
@property (nonatomic, readonly) double longitude;
// Metres above the ellipsoid; nil when the point has none.
@property (nonatomic, readonly, strong, nullable) NSNumber *altitude;

// The great-circle distance to another point, in metres: along a sphere of
// the Earth's mean radius (6 371 008.8 m), which is within 0.5% of the
// ellipsoid's. Altitudes take no part. It is what geo.distance answers.
- (double)distanceToPoint:(ODataGeographyPoint *)other;

// What a composite attribute holds of it: latitude, longitude, and
// altitude when there is one. From such a dictionary, nil where a latitude
// or a longitude is missing or out of its range.
+ (nullable instancetype)pointWithCoordinates:(nullable NSDictionary<NSString *, id> *)coordinates;
- (NSDictionary<NSString *, NSNumber *> *)coordinates;
// Whether the attribute is a composite with such a latitude and
// longitude; and whether it has an altitude too.
+ (BOOL)isKeptInCompositeAttribute:(nullable NSAttributeDescription *)attribute;
+ (BOOL)altitudeIsKeptInCompositeAttribute:(nullable NSAttributeDescription *)attribute;

// GeoJSON: { "type": "Point", "coordinates": [ longitude, latitude ] }, with
// the altitude third when there is one. Reading takes a Point with two or
// three numbers, a latitude and a longitude in their ranges, and a "crs"
// member only if it names EPSG:4326; anything else is nil.
+ (nullable instancetype)pointWithJSON:(nullable id)json;
- (NSDictionary<NSString *, id> *)JSONValue;

// Well-known text, as inside a URL literal's quotes:
// SRID=4326;POINT(longitude latitude), with the altitude third (POINT Z is
// read too). The SRID may be left out; one other than 4326 is nil.
+ (nullable instancetype)pointWithWellKnownText:(NSString *)text;
- (NSString *)wellKnownText;
// geography'SRID=4326;POINT(-122.3 47.6)'
- (NSString *)URLLiteral;

@end

// The value transformer of an attribute that holds a point (or an NSArray
// of points): to NSData by secure keyed archiving, and back. A class of
// this name too, so a model names it with no code to register it.
ODATAKIT_EXPORT NSString * const ODataGeographyPointTransformerName;  // @"ODataGeographyPointTransformer"

@interface ODataGeographyPointTransformer : NSValueTransformer
@end

// geo.distance as an NSExpression: the distance in metres between the
// points two expressions give, each a key path to a point attribute or a
// constant point; nil where either gives no point.
//
//   // Places?$filter=geo.distance(Location, geography'SRID=4326;POINT(-122.3 47.6)') lt 5000
//   NSExpression *distance = [ODataGeoDistanceExpression expressionForDistanceFromKeyPath:@"location" toPoint:here];
//   fetch.predicate = [NSComparisonPredicate predicateWithLeftExpression:distance
//                                                        rightExpression:[NSExpression expressionForConstantValue:@5000]
//                                                               modifier:NSDirectPredicateModifier
//                                                                   type:NSLessThanPredicateOperatorType options:0];
//   // &$orderby=geo.distance(Location, geography'SRID=4326;POINT(-122.3 47.6)')
//   fetch.sortDescriptors = @[ [ODataSortDescriptor sortDescriptorWithExpression:distance ascending:YES] ];
//
// ODataIncrementalStore writes it into $filter and $orderby; the service's
// predicate builder makes one of a geo.distance it is asked. Evaluated in
// memory, as by -[NSArray filteredArrayUsingPredicate:], it measures
// (-[ODataGeographyPoint distanceToPoint:]). No store evaluates it as it
// is: a fetch request of another store that carries one is refused by that
// store. ODataStorePredicate says it as FreeCoreData's SQL stores take it.
@interface ODataGeoDistanceExpression : NSExpression <NSSecureCoding>

+ (instancetype)expressionForDistanceFrom:(NSExpression *)from to:(NSExpression *)to;
+ (instancetype)expressionForDistanceFromKeyPath:(NSString *)keyPath toPoint:(ODataGeographyPoint *)point;

@property (nonatomic, readonly, strong) NSExpression *from;
@property (nonatomic, readonly, strong) NSExpression *to;

@end

NS_ASSUME_NONNULL_END
