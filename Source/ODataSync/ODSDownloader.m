// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// Down (docs/offline-sync.md, 4): each down and both set read whole the
// first time, with change tracking, and by its delta link after; applied
// by key, in a context writing as the remote's down author, and saved with
// the new delta link. A peer is no authority (docs/offline-sync.md, 7): its
// removals and the rows it lacks delete nothing here, and its rows of a
// down entity only add what is missing, or replace an older version (by
// the service's version counter, where the entity has one).

#import "ODSInternal.h"
#import <ODataKit/ODataError.h>
#import <ODataKit/ODataTransport.h>

// A delta link the remote no longer follows.
static const NSInteger ODSGone = 410;

// How long a delta link that brought nothing new is kept over the one
// given with it.
static const NSTimeInterval ODSDeltaLinkKept = 3600;

@implementation ODSDownloader {
  ODataSyncEngine *_engine;
  ODataSyncRemote *_remote;
  ODSModel *_model;
  ODSCodec *_codec;
  ODSRequests *_requests;
  ODataClient *_client;
  // Rows and removals the pages read so far held.
  NSUInteger _entries;
  // Links to objects of an entity read later (a cycle), made at the end;
  // till then, the delta links of the sets read since some waited, not
  // kept (a sync that stops reads those rows again, and their links).
  NSMutableDictionary *_waiting;
  NSMutableDictionary<NSString *, id> *_heldLinks;
  // What history says the app made since the outbox was filled (-sweep:…),
  // and how far it was read: each sweep reads only what came after.
  NSMutableSet<NSManagedObjectID *> *_made;
  NSPersistentHistoryToken *_madeUpTo;
  BOOL _madeRead;
}

- (instancetype)initWithEngine:(ODataSyncEngine *)engine remote:(ODataSyncRemote *)remote
{
  self = [super init];
  if (!self) return nil;
  _engine = engine;
  _remote = remote;
  _model = engine.model;
  _codec = engine.codec;
  _requests = [[ODSRequests alloc] initWithEngine:engine remote:remote];
  _client = [engine clientOf:remote];
  _waiting = [NSMutableDictionary dictionary];
  _heldLinks = [NSMutableDictionary dictionary];
  _made = [NSMutableSet set];
  return self;
}

// The links that waited for objects read later, made (those whose objects
// never came, unlinked); then the delta links held, kept; saved together.
- (BOOL)linkWaitingIn:(NSManagedObjectContext *)context error:(NSError **)error
{
  if (_waiting.count) [_codec linkWaiting:_waiting inContext:context];
  [_waiting removeAllObjects];
  if (_heldLinks.count) {
    NSManagedObject *state = [_engine.store stateOf:_remote inContext:context];
    NSMutableDictionary *links = [ODSUnarchive([state valueForKey:@"deltaLinks"]) ?: @{} mutableCopy];
    for (NSString *name in _heldLinks) {
      if (_heldLinks[name] == [NSNull null]) [links removeObjectForKey:name];
      else links[name] = _heldLinks[name];
      [_engine noteDeltaLinkSavedOf:_remote entity:name];
    }
    [state setValue:ODSArchive(links) forKey:@"deltaLinks"];
    [_heldLinks removeAllObjects];
  }
  return !context.hasChanges || [context save:error];
}

- (NSString *)author
{
  return [ODataSyncDownAuthorPrefix stringByAppendingString:_remote.identifier];
}

- (NSArray<NSEntityDescription *> *)entities
{
  return [_model rootEntitiesGoing:[NSSet setWithObjects:@(ODataSyncDirectionDown), @(ODataSyncDirectionBoth), nil] toward:_remote];
}

#pragma mark Requests

// A GET's JSON; *status the HTTP status of a failure (0: none came).
- (NSDictionary *)JSONAt:(NSURL *)url prefer:(NSString *)prefer status:(NSInteger *)status error:(NSError **)error
{
  // A page of so many rows at most, asked of every read.
  if (_remote.pageSize) {
    NSString *page = [NSString stringWithFormat:@"odata.maxpagesize=%lu", (unsigned long)_remote.pageSize];
    prefer = prefer ? [prefer stringByAppendingFormat:@", %@", page] : page;
  }
  NSMutableURLRequest *request = [_requests GET:url prefer:prefer];
  NSError *failure = nil;
  ODataHTTPResponse *response = [_client sendRequest:request error:&failure];
  if (status) *status = 0;
  if (!response) {
    if (status && failure.code > ODataIncrementalStoreErrorHTTP && failure.code < ODataIncrementalStoreErrorHTTP + 600) {
      *status = failure.code - ODataIncrementalStoreErrorHTTP;
    }
    if (error) *error = failure;
    return nil;
  }
  id json = [response JSONWithError:error];
  if (![json isKindOfClass:[NSDictionary class]]) {
    if (error && json) *error = ODSError(1, [NSString stringWithFormat:@"%@ did not answer with a JSON object", url]);
    return nil;
  }
  return json;
}

// The rows of a read, page after page; the delta link the last page gave.
- (NSArray<NSDictionary *> *)rowsAt:(NSURL *)url prefer:(NSString *)prefer deltaLink:(NSString **)deltaLink
                             status:(NSInteger *)status error:(NSError **)error
{
  NSMutableArray *rows = [NSMutableArray array];
  NSURL *next = url;
  if (deltaLink) *deltaLink = nil;
  while (next) {
    NSDictionary *page = [self JSONAt:next prefer:prefer status:status error:error];
    if (!page) return nil;
    id value = page[@"value"];
    if ([value isKindOfClass:[NSArray class]]) [rows addObjectsFromArray:value];
    NSString *nextLink = [page[@"@odata.nextLink"] isKindOfClass:[NSString class]] ? page[@"@odata.nextLink"] : nil;
    next = nextLink ? [_requests URLOfLink:nextLink relativeTo:next] : nil;
    NSString *delta = [page[@"@odata.deltaLink"] isKindOfClass:[NSString class]] ? page[@"@odata.deltaLink"] : nil;
    if (delta && deltaLink) *deltaLink = [_requests URLOfLink:delta relativeTo:url].absoluteString;
  }
  return rows;
}

#pragma mark Applying

// The local object a row names, made when there is none (of the type the
// row says).
- (NSManagedObject *)objectFor:(NSDictionary *)row entity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context
                       created:(BOOL *)created
{
  NSDictionary *key = [_codec keyFromJSON:row entity:entity];
  if (!key) return nil;
  NSManagedObject *object = [_codec objectOfEntity:entity key:key inContext:context];
  if (created) *created = object == nil;
  if (!object) {
    NSString *type = [row[@"@odata.type"] isKindOfClass:[NSString class]] ? row[@"@odata.type"] : nil;
    NSEntityDescription *concrete = type ? [_codec.mapper entity:entity forTypeName:type] : entity;
    object = [[NSManagedObject alloc] initWithEntity:concrete ?: entity insertIntoManagedObjectContext:context];
    for (NSString *name in key) [object setValue:key[name] forKey:name];
  }
  return object;
}

// A both object's row (nil: removed) when the device changed it too: a
// conflict, settled; YES when it was (and so is not applied here).
- (BOOL)settled:(NSDictionary *)row entity:(NSEntityDescription *)entity key:(NSDictionary *)key etag:(NSString *)etag
        context:(NSManagedObjectContext *)context
{
  if ([_model directionOfEntity:entity toward:_remote] != ODataSyncDirectionBoth) return NO;
  NSString *keyText = [_codec keyTextOf:key entity:entity];
  NSManagedObject *entry = [_engine.store entryOf:entity.name keyText:keyText remote:_remote inContext:context];
  if (entry && [[entry valueForKey:@"operation"] integerValue] == ODataSyncOperationRefresh) {
    // A conflict given up: this is the version it waited for.
    [context deleteObject:entry];
    entry = nil;
  }
  NSManagedObject *object = [_codec objectOfEntity:entity key:key inContext:context];
  NSDictionary *theirs = [_codec versionsOfRow:row entity:entity];
  // Deleted here: the row is an older copy (the deletion is to go), the
  // object made again by one that knew of it, or a change made without
  // knowing (a conflict), as the histories say.
  if (!object && row && [_engine.store isDeleted:entity.name keyText:keyText inContext:context]) {
    NSDictionary *deleted = [_engine.store deletedVersionsOf:entity.name keyText:keyText inContext:context];
    if (deleted.count && theirs.count) {
      ODSOrder order = ODSCompareVersions(theirs, deleted);
      if (order == ODSOrderAfter) {
        [_engine.store forgetDeletionOf:entity.name keyText:keyText inContext:context];
        [_engine agreeOn:row etag:etag of:entity keyText:keyText remote:_remote context:context];
        if (entry) [context deleteObject:entry];
        return NO;
      }
      if (!entry) entry = [_engine.store newEntryOf:entity key:key operation:ODataSyncOperationDelete remote:_remote context:context];
      if (order == ODSOrderConcurrent) {
        [_engine settleConflictOf:entity key:key entry:entry remoteRow:row etag:etag remote:_remote context:context];
      } else {
        [_engine agreeOn:row etag:etag of:entity keyText:keyText remote:_remote context:context];
      }
      return YES;
    }
    // No history to tell by: a peer brings nothing back.
    if (_remote.peer) return YES;
  }
  if (!entry) {
    NSDictionary *mine = [_codec versionsOfObject:object];
    if (row && object && theirs.count && mine.count) {
      switch (ODSCompareVersions(theirs, mine)) {
        case ODSOrderSame:
          [_engine agreeOn:row etag:etag of:entity keyText:keyText remote:_remote context:context];
          return YES;
        case ODSOrderAfter:
          [_engine agreeOn:row etag:etag of:entity keyText:keyText remote:_remote context:context];
          return NO;
        case ODSOrderBefore:
          // Older than this side's: this side's goes to it.
          return [_engine keepNewerThan:row etag:etag of:entity key:key remote:_remote context:context versions:YES];
        case ODSOrderConcurrent:
          // Changed here by way of another remote, and there: a conflict.
          entry = [_engine.store newEntryOf:entity key:key operation:ODataSyncOperationUpdate remote:_remote context:context];
          [_engine settleConflictOf:entity key:key entry:entry remoteRow:row etag:etag remote:_remote context:context];
          return YES;
      }
    }
    if (row && [_engine keepNewerThan:row etag:etag of:entity key:key remote:_remote context:context]) return YES;
    [_engine agreeOn:row etag:etag of:entity keyText:keyText remote:_remote context:context];
    return NO;
  }
  [_engine settleConflictOf:entity key:key entry:entry remoteRow:row etag:etag remote:_remote context:context];
  return YES;
}

// Rows applied: objects made first, then each row's values, so a to-one
// to a row of the same read finds it.
- (void)applyRows:(NSArray<NSDictionary *> *)rows entity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context
             seen:(NSMutableSet<NSString *> *)seen
{
  NSMutableArray *pairs = [NSMutableArray array];
  BOOL onlyMissing = _remote.peer && [_model directionOfEntity:entity] == ODataSyncDirectionDown;
  // Merged attributes come after, as deltas: each row that came, exchanged.
  BOOL merges = !onlyMissing && [_model mergesEntity:entity];
  NSAttributeDescription *version = onlyMissing ? [_model versionAttributeOf:entity] : nil;
  NSString *versionProperty = version ? [_codec.mapper propertyForAttribute:version] : nil;
  for (NSDictionary *row in rows) {
    if (![row isKindOfClass:[NSDictionary class]]) continue;
    NSDictionary *key = [_codec keyFromJSON:row entity:entity];
    if (!key) continue;
    [seen addObject:[_codec keyTextOf:key entity:entity]];
    if (merges) [_engine.store noteMergeOf:entity key:key remote:_remote context:context];
    NSString *etag = [row[@"@odata.etag"] isKindOfClass:[NSString class]] ? row[@"@odata.etag"] : nil;
    NSAttributeDescription *stamp = [_model modifiedAttributeOf:entity];
    if (stamp) [_engine.clock witness:row[[_codec.mapper propertyForAttribute:stamp]]];
    if ([self settled:row entity:entity key:key etag:etag context:context]) continue;
    // Deleted here: a peer that has not heard yet does not bring it back.
    if (_remote.peer && ![_codec objectOfEntity:entity key:key inContext:context] &&
        [_engine.store isDeleted:entity.name keyText:[_codec keyTextOf:key entity:entity] inContext:context]) continue;
    BOOL created = NO;
    NSManagedObject *object = [self objectFor:row entity:entity context:context created:&created];
    if (onlyMissing && !created) {
      // No version counter: nothing tells the peer's copy newer; only what
      // is missing here is taken.
      if (!version) continue;
      // The service's version, newer than this one: as good as from the service.
      id theirs = versionProperty ? row[versionProperty] : nil;
      id ours = [object valueForKey:version.name];
      if (![theirs respondsToSelector:@selector(longLongValue)] || (ours && [theirs longLongValue] <= [ours longLongValue])) continue;
    }
    if (object) [pairs addObject:@[ object, row ]];
  }
  NSUInteger changed = 0;
  for (NSArray *pair in pairs) {
    NSManagedObject *object = pair[0];
    [_codec applyJSON:pair[1] toObject:object waiting:_waiting];
    // A row as it is here already (a delta's echo, a peer's copy) is no download.
    if (object.isInserted || object.changedValues.count) changed++;
  }
  [_engine count:@"downloaded" by:changed];
  // Each row that came, changed or not: how far receiving is.
  [_engine progressed:rows.count];
}

- (void)removeObjectOfEntity:(NSEntityDescription *)entity key:(NSDictionary *)key context:(NSManagedObjectContext *)context
{
  if (_remote.peer) return;
  if ([self settled:nil entity:entity key:key etag:nil context:context]) return;
  NSManagedObject *object = [_codec objectOfEntity:entity key:key inContext:context];
  if (!object) return;
  [context deleteObject:object];
  [_engine count:@"removed" by:1];
  [_engine progressed:1];
}

- (void)forgetMade
{
  [_made removeAllObjects];
  _madeUpTo = nil;
  _madeRead = NO;
}

// Local objects of the set the remote did not name, deleted (but not one
// made here and not sent yet). Not a peer's.
- (void)sweep:(NSEntityDescription *)entity keeping:(NSSet<NSString *> *)seen context:(NSManagedObjectContext *)context
{
  if (_remote.peer) return;
  NSFetchRequest *fetch = [NSFetchRequest fetchRequestWithEntityName:entity.name];
  fetch.includesSubentities = YES;
  // The outbox was filled before the set was asked for, and the app saves
  // meanwhile: an object made since has no entry yet, and is as much this
  // device's to send. History is read for those once an object is found
  // that would go, and so after the objects were: one that is among them
  // is in the history read after. Read on from where the last sweep left
  // off, not from the outbox's token again.
  BOOL read = NO;
  for (NSManagedObject *object in [context executeFetchRequest:fetch error:NULL]) {
    NSDictionary *key = [_codec keyOfObject:object];
    NSString *keyText = [_codec keyTextOf:key entity:entity];
    if ([seen containsObject:keyText]) continue;
    NSManagedObject *entry = [_engine.store entryOf:entity.name keyText:keyText remote:_remote inContext:context];
    if (entry && [[entry valueForKey:@"operation"] integerValue] == ODataSyncOperationInsert) continue;
    if (!read) {
      _madeUpTo = [[[ODSUploader alloc] initWithEngine:_engine remote:_remote] addMade:_made after:_madeRead ? _madeUpTo : nil
                                                                                     in:context];
      _madeRead = read = YES;
    }
    if ([_made containsObject:object.objectID]) continue;
    if (entry) [context deleteObject:entry];
    [context deleteObject:object];
    [_engine count:@"removed" by:1];
    [_engine progressed:1];
  }
}

#pragma mark Reading

// The pages of a read, each applied and saved as it comes, the context
// emptied after (and the outbox's index read again): as many rows as there
// are, in the memory of a page. A delta's removed entries remove; every
// row's key into seen. The delta link the last page gave (saved by the
// caller, with the state, once all of them are in: a read that stops part
// way is read again, its rows applied again by key).
- (BOOL)applyPagesAt:(NSURL *)url prefer:(NSString *)prefer entity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context
                seen:(NSMutableSet *)seen deltaLink:(NSString **)deltaLink status:(NSInteger *)status error:(NSError **)error
{
  NSURL *next = url;
  NSString *link = nil;
  NSError *failure = nil;
  BOOL ok = YES;
  while (next && ok) {
    @autoreleasepool {
      NSError *e = nil;
      NSDictionary *page = [self JSONAt:next prefer:prefer status:status error:&e];
      if (!page) {
        failure = e;
        ok = NO;
        continue;
      }
      NSMutableArray *rows = [NSMutableArray array];
      for (NSDictionary *entry in [page[@"value"] isKindOfClass:[NSArray class]] ? page[@"value"] : @[]) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        _entries++;
        BOOL removed = entry[@"@odata.removed"] != nil || [entry[@"@odata.context"] hasSuffix:@"$deletedEntity"];
        if (!removed) {
          [rows addObject:entry];
          continue;
        }
        NSString *identifier = entry[@"@odata.id"] ?: entry[@"id"];
        NSDictionary *key = [identifier isKindOfClass:[NSString class]] ? [_codec keyFromID:identifier entity:NULL among:@[ entity ]] : nil;
        if (key) [self removeObjectOfEntity:entity key:key context:context];
      }
      [self applyRows:rows entity:entity context:context seen:seen];
      NSString *nextLink = [page[@"@odata.nextLink"] isKindOfClass:[NSString class]] ? page[@"@odata.nextLink"] : nil;
      NSString *delta = [page[@"@odata.deltaLink"] isKindOfClass:[NSString class]] ? page[@"@odata.deltaLink"] : nil;
      if (delta) link = [_requests URLOfLink:delta relativeTo:url].absoluteString;
      next = nextLink ? [_requests URLOfLink:nextLink relativeTo:next] : nil;
      // More to come: this page saved, and let go of.
      if (next) {
        if (![context save:&e]) {
          failure = e;
          ok = NO;
          continue;
        }
        [context reset];
        [_engine.store indexOutboxOf:_remote inContext:context];
      }
    }
  }
  if (!ok) {
    if (error) *error = failure;
    return NO;
  }
  if (deltaLink) *deltaLink = link;
  return YES;
}

// Whole: every row, by key; what the remote no longer has, gone.
- (BOOL)readWhole:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context deltaLink:(NSString **)deltaLink
            error:(NSError **)error
{
  NSURL *url = [_requests URLOfSet:entity keysOnly:NO error:error];
  if (!url) return NO;
  NSMutableSet *seen = [NSMutableSet set];
  if (![self applyPagesAt:url prefer:@"odata.track-changes" entity:entity context:context seen:seen deltaLink:deltaLink status:NULL error:error])
    return NO;
  [self sweep:entity keeping:seen context:context];
  return YES;
}

// Whether a link is the service root's: its scheme, host and port, and
// under its path.
static BOOL ODSLinkIsUnder(NSString *link, NSURL *root)
{
  NSURL *url = [NSURL URLWithString:link];
  if (!url.host || !root.host) return NO;
  if ([url.scheme caseInsensitiveCompare:root.scheme] != NSOrderedSame || [url.host caseInsensitiveCompare:root.host] != NSOrderedSame) return NO;
  NSInteger port = url.port ? url.port.integerValue : [url.scheme.lowercaseString isEqual:@"https"] ? 443 : 80;
  NSInteger rootPort = root.port ? root.port.integerValue : [root.scheme.lowercaseString isEqual:@"https"] ? 443 : 80;
  if (port != rootPort) return NO;
  NSString *path = root.path.length ? root.path : @"/";
  if (![path hasSuffix:@"/"]) path = [path stringByAppendingString:@"/"];
  NSString *linkPath = url.path.length ? url.path : @"/";
  return [[linkPath stringByAppendingString:@"/"] hasPrefix:path];
}

// By the delta link: rows changed, rows removed. NO with *gone when the
// remote no longer follows it (410).
- (BOOL)follow:(NSString *)link entity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context
     deltaLink:(NSString **)deltaLink gone:(BOOL *)gone error:(NSError **)error
{
  NSInteger status = 0;
  NSError *failure = nil;
  if (![self applyPagesAt:[_requests URLOfLink:link relativeTo:nil] prefer:nil entity:entity context:context seen:[NSMutableSet set]
                deltaLink:deltaLink status:&status error:&failure]) {
    *gone = status == ODSGone;
    if (!*gone && error) *error = failure;
    return NO;
  }
  return YES;
}

- (BOOL)downloadEntity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context error:(NSError **)error
{
  OTSpan *span = [_engine.tracer startSpanNamed:[@"download " stringByAppendingString:entity.name] attributes:nil];
  NSManagedObject *state = [_engine.store stateOf:_remote inContext:context];
  NSDictionary *linksBefore = ODSUnarchive([state valueForKey:@"deltaLinks"]) ?: @{};
  NSDictionary *filtersBefore = ODSUnarchive([state valueForKey:@"filters"]) ?: @{};
  NSMutableDictionary *links = [linksBefore mutableCopy];
  NSMutableDictionary *filters = [filtersBefore mutableCopy];
  NSString *filter = _remote.filters[entity.name];
  NSString *link = links[entity.name];
  // A filter that changed is another set: read again.
  if (link && !(filters[entity.name] == filter || [filters[entity.name] isEqual:filter])) link = nil;
  // A link somewhere other than the remote (given by a service that named
  // itself otherwise for a while: its host's own name, unset its root),
  // which may never answer here: read again.
  if (link && !ODSLinkIsUnder(link, _remote.serviceRoot)) link = nil;
  NSString *next = nil;
  BOOL ok = NO;
  _entries = 0;
  if (link) {
    BOOL gone = NO;
    ok = [self follow:link entity:entity context:context deltaLink:&next gone:&gone error:error];
    if (!ok && !gone) {
      [span end];
      return NO;
    }
    [span setAttribute:@(gone) forKey:@"odatasync.delta_gone"];
  }
  if (!ok && ![self readWhole:entity context:context deltaLink:&next error:error]) {
    [span end];
    return NO;
  }
  // Nothing new by the link: it is kept, not the one given now, which may
  // differ only by when it was given (ODataService's do) -- else every sync
  // of a remote with nothing new would write a link. A link given an hour
  // after the one kept is kept instead, so the one kept stays well within
  // the history a service keeps.
  NSString *setName = entity.name;
  if (ok && link && next && !_entries) {
    NSDate *saved = [_engine deltaLinkSavedOf:_remote entity:setName];
    if (saved && -saved.timeIntervalSinceNow < ODSDeltaLinkKept) next = link;
  }
  // Read again: the context was emptied between pages.
  state = [_engine.store stateOf:_remote inContext:context];
  // Links waiting (this set's, or an earlier one's): its delta link kept
  // with them, at the end (-linkWaitingIn:...).
  if (_waiting.count) {
    _heldLinks[entity.name] = next ?: (id)[NSNull null];
    next = linksBefore[entity.name];
  }
  if (next) links[entity.name] = next; else [links removeObjectForKey:entity.name];
  if (filter) filters[entity.name] = filter; else [filters removeObjectForKey:entity.name];
  // Kept only when they moved: a link written again unchanged (each sync
  // of a remote with nothing new) would be a transaction in the history
  // for nothing.
  if (![links isEqualToDictionary:linksBefore]) {
    [state setValue:ODSArchive(links) forKey:@"deltaLinks"];
    [_engine noteDeltaLinkSavedOf:_remote entity:setName];
  }
  if (![filters isEqualToDictionary:filtersBefore]) [state setValue:ODSArchive(filters) forKey:@"filters"];
  // The rows and the link that follows them, together.
  ok = [context save:error];
  [span end];
  return ok;
}

- (BOOL)download:(NSError **)error
{
  [_engine beginPhase:ODataSyncPhaseReceiving remote:_remote total:0];
  [_waiting removeAllObjects];
  [_heldLinks removeAllObjects];
  [self forgetMade];
  NSManagedObjectContext *context = [_engine.store contextWritingAs:[self author]];
  __block BOOL ok = YES;
  __block NSError *failure = nil;
  [context performBlockAndWait:^{
    [self->_engine.store indexOutboxOf:self->_remote inContext:context];
    for (NSEntityDescription *entity in [self entities]) {
      NSError *e = nil;
      if (![self downloadEntity:entity context:context error:&e]) {
        failure = e;
        ok = NO;
        [context rollback];
        break;
      }
    }
    NSError *e = nil;
    if (ok && ![self linkWaitingIn:context error:&e]) {
      failure = e;
      ok = NO;
    }
    [self->_engine.store endOutboxIndex];
  }];
  if (!ok && error) *error = failure;
  return ok;
}

#pragma mark Reconciling

- (BOOL)reconcileEntity:(NSEntityDescription *)entity context:(NSManagedObjectContext *)context error:(NSError **)error
{
  NSURL *url = [_requests URLOfSet:entity keysOnly:YES error:error];
  NSArray *rows = url ? [self rowsAt:url prefer:nil deltaLink:NULL status:NULL error:error] : nil;
  if (!rows) return NO;
  NSMutableDictionary<NSString *, NSDictionary *> *remote = [NSMutableDictionary dictionary];
  for (NSDictionary *row in rows) {
    NSDictionary *key = [row isKindOfClass:[NSDictionary class]] ? [_codec keyFromJSON:row entity:entity] : nil;
    if (key) remote[[_codec keyTextOf:key entity:entity]] = key;
  }
  [self sweep:entity keeping:[NSSet setWithArray:remote.allKeys] context:context];
  // What it has that is not here: read, a few keys at a time.
  NSMutableArray *missing = [NSMutableArray array];
  for (NSString *keyText in remote) {
    if (![_codec objectOfEntity:entity key:remote[keyText] inContext:context]) [missing addObject:remote[keyText]];
  }
  for (NSUInteger at = 0; at < missing.count; at += 40) {
    NSArray *keys = [missing subarrayWithRange:NSMakeRange(at, MIN(40u, missing.count - at))];
    NSURL *url = [_requests URLOfSet:entity keys:keys error:error];
    NSArray *found = url ? [self rowsAt:url prefer:nil deltaLink:NULL status:NULL error:error] : nil;
    if (!found) return NO;
    [self applyRows:found entity:entity context:context seen:[NSMutableSet set]];
  }
  return [context save:error];
}

- (BOOL)reconcile:(NSError **)error
{
  [_engine beginPhase:ODataSyncPhaseReceiving remote:_remote total:0];
  [_waiting removeAllObjects];
  [_heldLinks removeAllObjects];
  [self forgetMade];
  NSManagedObjectContext *context = [_engine.store contextWritingAs:[self author]];
  __block BOOL ok = YES;
  __block NSError *failure = nil;
  [context performBlockAndWait:^{
    for (NSEntityDescription *entity in [self entities]) {
      NSError *e = nil;
      if (![self reconcileEntity:entity context:context error:&e]) {
        failure = e;
        ok = NO;
        [context rollback];
        return;
      }
    }
    NSError *e = nil;
    if (![self linkWaitingIn:context error:&e]) {
      failure = e;
      ok = NO;
    }
  }];
  if (!ok && error) *error = failure;
  return ok;
}

#pragma mark One object

- (NSDictionary *)rowOfEntity:(NSEntityDescription *)entity key:(NSDictionary *)key status:(NSInteger *)status error:(NSError **)error
{
  NSURL *url = [_requests URLOfObject:entity key:key error:error];
  return url ? [self JSONAt:url prefer:nil status:status error:error] : nil;
}

- (BOOL)refreshObjectOfEntity:(NSEntityDescription *)entity key:(NSDictionary *)key context:(NSManagedObjectContext *)context
                        error:(NSError **)error
{
  NSEntityDescription *root = [_model rootOf:entity];
  NSInteger status = 0;
  NSError *failure = nil;
  NSDictionary *row = [self rowOfEntity:root key:key status:&status error:&failure];
  NSManagedObject *object = [_codec objectOfEntity:root key:key inContext:context];
  NSString *keyText = [_codec keyTextOf:key entity:root];
  if (!row) {
    if (status != 404) {
      if (error) *error = failure;
      return NO;
    }
    if (object && !_remote.peer) {
      [context deleteObject:object];
      [_engine count:@"removed" by:1];
      [_engine progressed:1];
    }
    [_engine agreeOn:nil etag:nil of:root keyText:keyText remote:_remote context:context];
    return YES;
  }
  if (!object) object = [self objectFor:row entity:root context:context created:NULL];
  [_codec applyJSON:row toObject:object];
  [_engine count:@"downloaded" by:1];
  NSString *etag = [row[@"@odata.etag"] isKindOfClass:[NSString class]] ? row[@"@odata.etag"] : nil;
  [_engine agreeOn:row etag:etag of:root keyText:keyText remote:_remote context:context];
  return YES;
}

@end
