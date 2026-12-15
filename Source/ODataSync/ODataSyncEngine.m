// Copyright (C) 2026 OIS contributors
// SPDX-License-Identifier: LGPL-2.1-or-later
//
// The engine: its remotes, in turn, each read from and sent to; the
// resolvers; what a sync did; the app's view of the outbox. The work is
// its parts' (ODSInternal.h): what the model says (ODSModel), OData's
// values (ODSCodec) and requests (ODSRequests), what is kept in the store
// (ODSStore), the clocks (ODSClock), every save watched (ODSRecorder),
// down (ODSDownloader), up (ODSUploader), conflicts (ODSConflicts).

#import "ODSInternal.h"
#import <objc/message.h>

NSString * const ODataSyncErrorDomain = @"org.gnu.ois.ODataSync";
NSString * const ODataSyncDownAuthorPrefix = @"ODataSync.down.";
NSString * const ODataSyncBookkeepingAuthor = @"ODataSync.bookkeeping";
NSString * const ODataSyncReplicaHeader = @"ODataSync-Replica";

NSError *ODSError(NSInteger code, NSString *message)
{
  return [NSError errorWithDomain:ODataSyncErrorDomain code:code userInfo:@{ NSLocalizedDescriptionKey: message ?: @"" }];
}

NSData *ODSArchive(id plist)
{
  if (!plist) return nil;
  return [NSKeyedArchiver archivedDataWithRootObject:plist requiringSecureCoding:NO error:NULL];
}

id ODSUnarchive(NSData *data)
{
  return ODSUnarchiveReporting(data, NULL);
}

id ODSUnarchiveReporting(NSData *data, NSError **error)
{
  if (!data.length) {
    if (error) *error = ODSError(0, @"nothing was kept");
    return nil;
  }
  NSSet *classes = [NSSet setWithObjects:[NSDictionary class], [NSArray class], [NSString class], [NSNumber class], [NSDate class],
                                         [NSUUID class], [NSDecimalNumber class], [NSData class], [NSNull class], [NSSet class], nil];
  NSError *failure = nil;
  id object = [NSKeyedUnarchiver unarchivedObjectOfClasses:classes fromData:data error:&failure];
  if (!object && error) *error = failure ?: ODSError(0, @"it is not an archive");
  return object;
}

// The compiled model's file itself, unarchived: both Core Datas write a
// .mom as a keyed archive of the model, its root "root". What Apple's
// -initWithContentsOfURL: gives is immutable at once; this is the caller's.
NSManagedObjectModel *ODataSyncModelAtURL(NSURL *url, NSError **error)
{
  NSString *path = url.path;
  BOOL directory = NO;
  if (path && [[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&directory] && directory) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"VersionInfo.plist"]];
    NSString *current = info[@"NSManagedObjectModel_CurrentVersionName"];
    NSString *mom = nil;
    if ([current isKindOfClass:[NSString class]]) {
      mom = [path stringByAppendingPathComponent:[current stringByAppendingPathExtension:@"mom"]];
    } else {
      NSArray *names = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:NULL] sortedArrayUsingSelector:@selector(compare:)];
      for (NSString *name in names) {
        if ([name.pathExtension isEqualToString:@"mom"]) {
          mom = [path stringByAppendingPathComponent:name];
          break;
        }
      }
    }
    path = mom;
  }
  NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
  NSManagedObjectModel *model = nil;
  if (data) {
    // gnustep-base registers Apple's archive names for predicates and
    // expressions (NSKeyPathExpression, ...) as these classes initialize.
    [NSPredicate class];
    [NSExpression class];
    // The initializer both Foundations have (Apple's newer one, and the
    // root key's constant, gnustep-base has not); not secure coding, as a
    // model's classes are many.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingWithData:data];
#pragma clang diagnostic pop
    @try {
      id root = [unarchiver decodeObjectForKey:@"root"];
      if ([root isKindOfClass:[NSManagedObjectModel class]]) model = root;
    } @catch (NSException *exception) {
      model = nil;
    }
    [unarchiver finishDecoding];
  }
  if (!model && error) *error = ODSError(0, [NSString stringWithFormat:@"%@ is not a compiled model", url.path ?: url.absoluteString]);
  return model;
}

@implementation ODataSyncEngine {
  NSMutableArray<ODataSyncRemote *> *_remotes;
  NSLock *_running;
  NSMutableDictionary<NSString *, NSNumber *> *_tally;
  NSMutableDictionary<NSString *, id<ODataSyncResolving>> *_resolvers;
  NSMutableDictionary<NSString *, id<ODataSyncMerging>> *_mergers;
  ODSRecorder *_recorder;
  // The phase going (progress), what it counts, and when it was last told.
  ODataSyncRemote *_phaseRemote;
  ODataSyncPhase _phase;
  NSUInteger _phaseDone, _phaseTotal, _phaseToldDone;
  NSTimeInterval _phaseTold;
  // When each remote's delta link for each set was last saved, by
  // "identifier entity".
  NSMutableDictionary<NSString *, NSDate *> *_linksSaved;
}

+ (void)addBookkeepingToModel:(NSManagedObjectModel *)model configuration:(NSString *)configuration
{
  [ODSStore addBookkeepingToModel:model configuration:configuration];
}

+ (NSManagedObjectModel *)modelWithBookkeepingAtURL:(NSURL *)url configuration:(NSString *)configuration error:(NSError **)error
{
  NSManagedObjectModel *model = ODataSyncModelAtURL(url, error);
  if (model) [self addBookkeepingToModel:model configuration:configuration];
  return model;
}

- (instancetype)initWithCoordinator:(NSPersistentStoreCoordinator *)coordinator
{
  return [self initWithCoordinator:coordinator service:NO];
}

- (NSPersistentStore *)persistentStore
{
  return _store.persistentStore;
}

- (void)setPersistentStore:(NSPersistentStore *)store
{
  _store.persistentStore = store;
}

- (instancetype)initServiceWithCoordinator:(NSPersistentStoreCoordinator *)coordinator
{
  return [self initWithCoordinator:coordinator service:YES];
}

- (instancetype)initWithCoordinator:(NSPersistentStoreCoordinator *)coordinator service:(BOOL)service
{
  self = [super init];
  if (!self) return nil;
  _coordinator = coordinator;
  _service = service;
  _model = [[ODSModel alloc] initWithModel:coordinator.managedObjectModel];
  _codec = [[ODSCodec alloc] initWithModel:_model];
  _store = [[ODSStore alloc] initWithCoordinator:coordinator codec:_codec];
  _clock = [[ODSClock alloc] initWithStore:_store service:service];
  _remotes = [NSMutableArray array];
  _running = [[NSLock alloc] init];
  _tally = [NSMutableDictionary dictionary];
  _tracer = [OTTracer tracerNamed:@"ODataSync" version:nil];
  _resolvers = [NSMutableDictionary dictionary];
  _mergers = [NSMutableDictionary dictionary];
  _tombstoneRetention = 30 * 24 * 3600;
  // Its version identifiers (Xcode's Core Data Model Identifier), the
  // empty one left out: none, no version.
  NSArray *identifiers = [[[coordinator.managedObjectModel.versionIdentifiers.allObjects valueForKey:@"description"]
                             filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
                             sortedArrayUsingSelector:@selector(compare:)];
  _modelVersion = identifiers.count ? [identifiers componentsJoinedByString:@","] : nil;
  // Every save watched: the app's changes stamped and counted, deletions kept.
  _recorder = [[ODSRecorder alloc] initWithEngine:self];
  return self;
}

#pragma mark Remotes, resolvers

- (NSArray<ODataSyncRemote *> *)remotes
{
  @synchronized (self) {
    return [_remotes copy];
  }
}

- (void)addRemote:(ODataSyncRemote *)remote
{
  @synchronized (self) {
    [_remotes addObject:remote];
  }
}

- (void)removeRemote:(ODataSyncRemote *)remote
{
  @synchronized (self) {
    [_remotes removeObject:remote];
  }
}

- (ODataSyncRemote *)remoteWithIdentifier:(NSString *)identifier
{
  for (ODataSyncRemote *remote in self.remotes) {
    if ([remote.identifier isEqualToString:identifier]) return remote;
  }
  return nil;
}

- (ODataClient *)clientOf:(ODataSyncRemote *)remote
{
  ODataConfiguration *configuration = remote.configuration;
  configuration.version = @"4.01";
  ODataClient *client = [[ODataClient alloc] initWithConfiguration:configuration];
  client.transport = remote.transport;
  return client;
}

- (NSDate *)deltaLinkSavedOf:(ODataSyncRemote *)remote entity:(NSString *)entityName
{
  @synchronized (self) {
    return _linksSaved[[NSString stringWithFormat:@"%@ %@", remote.identifier, entityName]];
  }
}

- (void)noteDeltaLinkSavedOf:(ODataSyncRemote *)remote entity:(NSString *)entityName
{
  @synchronized (self) {
    if (!_linksSaved) _linksSaved = [NSMutableDictionary dictionary];
    _linksSaved[[NSString stringWithFormat:@"%@ %@", remote.identifier, entityName]] = [NSDate date];
  }
}

- (id<ODataSyncResolving>)resolverForEntityName:(NSString *)entityName
{
  @synchronized (_resolvers) {
    return _resolvers[entityName];
  }
}

- (void)setMerger:(id<ODataSyncMerging>)merger forName:(NSString *)name
{
  @synchronized (_mergers) {
    if (merger) _mergers[name] = merger;
    else [_mergers removeObjectForKey:name];
  }
}

- (id<ODataSyncMerging>)mergerForName:(NSString *)name
{
  if (!name) return nil;
  @synchronized (_mergers) {
    return _mergers[name];
  }
}

- (void)setResolver:(id<ODataSyncResolving>)resolver forEntityName:(NSString *)entityName
{
  @synchronized (_resolvers) {
    _resolvers[entityName] = resolver;
  }
}

- (NSString *)replicaID
{
  return [_store replicaID];
}

#pragma mark What a sync did

- (NSMutableDictionary<NSString *, NSNumber *> *)tally
{
  return _tally;
}

- (void)count:(NSString *)what by:(NSUInteger)n
{
  @synchronized (_tally) {
    _tally[what] = @([_tally[what] unsignedIntegerValue] + n);
  }
}

// Under _tally: the phase going, when it is to be told: a few times a
// second at most, and as soon as all its total is done; final, when it
// ends: what it came to, unless that was told already.
- (ODataSyncProgress *)progressDue:(BOOL)final
{
  if (!_phaseRemote) return nil;
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  BOOL all = _phaseTotal && _phaseDone >= _phaseTotal;
  BOOL due = _phaseDone != _phaseToldDone && (final || all || now - _phaseTold >= 0.25);
  if (!due) return nil;
  _phaseTold = now;
  _phaseToldDone = _phaseDone;
  // More done than waited (a change made meanwhile): the total grows.
  NSUInteger total = _phaseTotal && _phaseDone > _phaseTotal ? _phaseDone : _phaseTotal;
  return [[ODataSyncProgress alloc] initWithRemote:_phaseRemote phase:_phase completed:_phaseDone total:total];
}

- (void)progressed:(NSUInteger)n
{
  ODataSyncProgress *progress = nil;
  @synchronized (_tally) {
    _phaseDone += n;
    progress = [self progressDue:NO];
  }
  [self tellProgress:progress];
}

- (void)phaseDone:(NSUInteger)done
{
  ODataSyncProgress *progress = nil;
  @synchronized (_tally) {
    _phaseDone = done;
    progress = [self progressDue:NO];
  }
  [self tellProgress:progress];
}

- (void)beginPhase:(ODataSyncPhase)phase remote:(ODataSyncRemote *)remote total:(NSUInteger)total
{
  ODataSyncProgress *ended, *progress;
  @synchronized (_tally) {
    ended = [self progressDue:YES];
    _phase = phase;
    _phaseRemote = remote;
    _phaseDone = _phaseToldDone = 0;
    _phaseTotal = total;
    _phaseTold = [NSDate timeIntervalSinceReferenceDate];
    progress = [[ODataSyncProgress alloc] initWithRemote:remote phase:phase completed:0 total:total];
  }
  [self tellProgress:ended];
  [self tellProgress:progress];
}

// The sync over: the phase going told as it ended; what is counted after
// is no phase's.
- (void)endPhases
{
  ODataSyncProgress *ended;
  @synchronized (_tally) {
    ended = [self progressDue:YES];
    _phaseRemote = nil;
  }
  [self tellProgress:ended];
}

- (void)tellProgress:(ODataSyncProgress *)progress
{
  if (!progress) return;
  id<ODataSyncDelegate> delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(syncEngine:didProgress:)]) [delegate syncEngine:self didProgress:progress];
}

- (void)setAside:(ODataSyncIssue *)issue
{
  [self count:@"refused" by:1];
  id<ODataSyncDelegate> delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(syncEngine:didSetAside:)]) [delegate syncEngine:self didSetAside:issue];
}

- (void)ignoredLocalChangeTo:(NSManagedObjectID *)objectID
{
  id<ODataSyncDelegate> delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(syncEngine:ignoredLocalChangeToObject:)]) [delegate syncEngine:self ignoredLocalChangeToObject:objectID];
}

#pragma mark Syncing

- (void)pruneTombstones
{
  if (self.tombstoneRetention > 0) [_store forgetDeletionsBefore:[NSDate dateWithTimeIntervalSinceNow:-self.tombstoneRetention]];
}

- (void)noticeModelVersion
{
  [_store noticeModelVersion:self.modelVersion];
}

- (BOOL)syncWithError:(NSError **)error
{
  [_running lock];
  // Unlocked whatever happens: an exception out of a sync leaves the
  // engine able to sync again.
  @try {
    return [self syncLocked:error];
  } @finally {
    [_running unlock];
  }
}

- (BOOL)syncWithRemote:(ODataSyncRemote *)remote error:(NSError **)error
{
  [_running lock];
  @try {
    // A remote while it syncs (its state kept under its identifier), alone.
    BOOL added = ![self.remotes containsObject:remote];
    if (added) [self addRemote:remote];
    @synchronized (_tally) {
      [_tally removeAllObjects];
    }
    [self noticeModelVersion];
    BOOL ok = [self downloadFromRemote:remote error:error] && [self uploadToRemote:remote error:error];
    [self endPhases];
    @synchronized (_tally) {
      _lastResult = [[ODataSyncResult alloc] initWithTally:_tally];
    }
    if (added) [self removeRemote:remote];
    return ok;
  } @finally {
    [_running unlock];
  }
}

- (BOOL)syncLocked:(NSError **)error
{
  @synchronized (_tally) {
    [_tally removeAllObjects];
  }
  OTSpan *span = [self.tracer startSpanNamed:@"sync" attributes:nil];
  [self pruneTombstones];
  [self noticeModelVersion];
  BOOL ok = YES;
  for (ODataSyncRemote *remote in self.remotes) {
    if (![self downloadFromRemote:remote error:error] || ![self uploadToRemote:remote error:error]) {
      ok = NO;
      break;
    }
  }
  [self endPhases];
  @synchronized (_tally) {
    _lastResult = [[ODataSyncResult alloc] initWithTally:_tally];
  }
  if (!ok && error) [span recordError:*error];
  [span end];
  return ok;
}

- (void)syncWithTarget:(id)target action:(SEL)action
{
  [NSThread detachNewThreadSelector:@selector(runSyncFor:) toTarget:self withObject:@[ target, NSStringFromSelector(action) ]];
}

- (void)runSyncFor:(NSArray *)reply
{
  @autoreleasepool {
    NSError *error = nil;
    BOOL ok = [self syncWithError:&error];
    ODataSyncResult *result = ok ? self.lastResult : nil;
    id target = reply[0];
    SEL action = NSSelectorFromString(reply[1]);
    dispatch_async(dispatch_get_main_queue(), ^{
      void (*send)(id, SEL, id, id) = (void (*)(id, SEL, id, id))objc_msgSend;
      send(target, action, result, ok ? nil : error);
    });
  }
}

- (BOOL)downloadFromRemote:(ODataSyncRemote *)remote error:(NSError **)error
{
  // The names requests are written of, checked before any is sent; then
  // what the device changed and has not sent, known first.
  return [self.model checkNames:error] && [[[ODSUploader alloc] initWithEngine:self remote:remote] collect:error] &&
         [[[ODSDownloader alloc] initWithEngine:self remote:remote] download:error];
}

- (BOOL)uploadToRemote:(ODataSyncRemote *)remote error:(NSError **)error
{
  [self noticeModelVersion];
  return [self.model checkNames:error] && [[[ODSUploader alloc] initWithEngine:self remote:remote] upload:error];
}

- (BOOL)reconcileWithRemote:(ODataSyncRemote *)remote error:(NSError **)error
{
  return [self.model checkNames:error] && [[[ODSUploader alloc] initWithEngine:self remote:remote] collect:error] &&
         [[[ODSDownloader alloc] initWithEngine:self remote:remote] reconcile:error];
}

- (NSDictionary *)peerTokenFromRemote:(ODataSyncRemote *)remote thumbprint:(NSString *)thumbprint error:(NSError **)error
{
  NSURL *url = [NSURL URLWithString:@"PeerToken" relativeToURL:remote.serviceRoot].absoluteURL;
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
  request.HTTPMethod = @"POST";
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"Replica": self.replicaID, @"Thumbprint": thumbprint } options:0 error:NULL];
  ODataHTTPResponse *response = [[self clientOf:remote] sendRequest:request error:error];
  id json = [response JSONWithError:error];
  // An Edm.Untyped result, as itself or under value.
  NSDictionary *answer = [json isKindOfClass:[NSDictionary class]] && [json[@"value"] isKindOfClass:[NSDictionary class]] ? json[@"value"] : json;
  if (![answer isKindOfClass:[NSDictionary class]] || ![answer[@"Token"] isKindOfClass:[NSString class]]) {
    if (error && response) *error = ODSError(1, @"The remote's PeerToken answer is not one");
    return nil;
  }
  return answer;
}

#pragma mark The outbox

- (NSArray<ODataSyncChange *> *)pendingChanges
{
  // Not while a sync runs (it collects too, and the main thread should not
  // wait for it): what is in the outbox then.
  if ([_running tryLock]) {
    for (ODataSyncRemote *remote in self.remotes) [[[ODSUploader alloc] initWithEngine:self remote:remote] collect:NULL];
    [_running unlock];
  }
  return [_store pendingChanges];
}

- (NSArray<ODataSyncIssue *> *)issues
{
  return [_store issues];
}

- (void)retryIssue:(ODataSyncIssue *)issue
{
  [_store changeIssue:issue discarding:NO];
}

- (void)discardIssue:(ODataSyncIssue *)issue
{
  [_store changeIssue:issue discarding:YES];
}

- (BOOL)exchangeAllMergedAttributesWithError:(NSError **)error
{
  [_running lock];
  __block BOOL ok = YES;
  __block NSError *failure = nil;
  @try {
    NSManagedObjectContext *context = [_store contextWritingAs:ODataSyncBookkeepingAuthor];
    [context performBlockAndWait:^{
      NSSet *up = [NSSet setWithObjects:@(ODataSyncDirectionUp), @(ODataSyncDirectionBoth), nil];
      for (ODataSyncRemote *remote in self.remotes) {
        for (NSEntityDescription *root in [self->_model rootEntitiesGoing:up toward:remote]) {
          if (![self->_model mergesEntity:root]) continue;
          NSFetchRequest *fetch = [self->_store requestFor:root.name];
          fetch.includesSubentities = YES;
          fetch.resultType = NSManagedObjectIDResultType;
          NSArray<NSManagedObjectID *> *ids = [context executeFetchRequest:fetch error:NULL] ?: @[];
          // A batch at a time, saved and let go of; the remote's entries
          // read once a batch, not looked for one by one.
          for (NSUInteger start = 0; start < ids.count && ok; start += 500) {
            @autoreleasepool {
              [self->_store indexOutboxOf:remote inContext:context];
              for (NSManagedObjectID *objectID in [ids subarrayWithRange:NSMakeRange(start, MIN(500u, ids.count - start))]) {
                NSManagedObject *object = [context existingObjectWithID:objectID error:NULL];
                NSDictionary *key = object ? [self->_codec keyOfObject:object] : nil;
                if (key.count) [self->_store noteMergeOf:root key:key remote:remote context:context];
              }
              [self->_store endOutboxIndex];
              NSError *e = nil;
              ok = [context save:&e];
              if (!ok) failure = e;
              [context reset];
            }
          }
        }
      }
    }];
  } @finally {
    [_running unlock];
  }
  if (!ok && error) *error = failure;
  return ok;
}

@end
