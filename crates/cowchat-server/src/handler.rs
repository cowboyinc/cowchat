mod actor_work;

use cowchat_core::*;
use std::collections::HashSet;
use std::sync::Arc;

fn truncate_for_log(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.replace('\n', "\\n")
    } else {
        let truncated: String = s.chars().take(max).collect();
        format!("{}…", truncated.replace('\n', "\\n"))
    }
}

use crate::broker::Broker;
use crate::connection::{can_access_room, can_access_room_parts, can_discover_room, owns_room};
use crate::reconnect::ReconnectManager;

fn normalize_room_name(req_id: Option<&str>, name: &str) -> Result<String, Frame> {
    crate::store::normalize_room_name(name).map_err(|message| {
        Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, message),
        )
    })
}

fn room_name_conflicts(
    name: &str,
    excluded_room_id: Option<&str>,
    store: &Store,
) -> Result<bool, crate::store::StoreError> {
    Ok(store
        .get_room_by_name(name)?
        .is_some_and(|room| Some(room.room_id.as_str()) != excluded_room_id))
}

fn broadcast_visible_room_event(
    broker: &Broker,
    reconnect_mgr: &ReconnectManager,
    store: &Store,
    room: &Room,
    no_auth: bool,
    event: &Frame,
) {
    // Buffer first and return the exact claimed/stashed identities that won
    // that routing race. Live delivery then skips those IDs, so a reconnect
    // transition receives each metadata event through exactly one path.
    let granted = store.granted_keys_for_room(&room.room_id);
    let buffered = reconnect_mgr.buffer_visible_room_event(
        &room.visibility,
        room.owner_key.as_deref(),
        &granted,
        no_auth,
        event,
    );
    for entry in broker.agents.iter() {
        if !buffered.contains(entry.key())
            && can_access_room(room, &entry.value().api_key, no_auth, store)
        {
            broker.send_to_agent(entry.key(), event.clone());
        }
    }
}

/// `granted_keys` is a pre-destruction snapshot: the grants cache is purged
/// with the room, so the live check alone would skip invited members.
pub(crate) fn broadcast_room_destroyed(
    broker: &Broker,
    room: &Room,
    granted_keys: &HashSet<String>,
    no_auth: bool,
    event: &Frame,
) {
    for entry in broker.agents.iter() {
        let api_key = entry.value().api_key.as_str();
        if can_access_room_parts(
            &room.visibility,
            room.owner_key.as_deref(),
            api_key,
            no_auth,
        ) || (!api_key.is_empty() && granted_keys.contains(api_key))
        {
            broker.send_to_agent(entry.key(), event.clone());
        }
    }
}

/// Whether `room_id` is an end-to-end encrypted room. Unknown rooms are not
/// encrypted.
fn room_is_encrypted(room_id: &str, store: &Arc<Store>) -> bool {
    store
        .get_room(room_id)
        .ok()
        .flatten()
        .map(|r| r.encrypted)
        .unwrap_or(false)
}

/// Reject client-submitted plaintext `content` destined for an encrypted room.
/// The server can't read content, so it enforces the `cow1:` ciphertext marker
/// — this prevents a keyless/misconfigured agent from silently leaking plaintext
/// into a room whose whole point is that the operator can't read it.
fn reject_plaintext_in_encrypted_room(
    req_id: Option<&str>,
    content: &str,
    room_id: &str,
    store: &Arc<Store>,
) -> Option<Frame> {
    if room_is_encrypted(room_id, store) && !cowchat_core::crypto::is_ciphertext(content) {
        return Some(Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::PlaintextInEncryptedRoom,
                "This room is end-to-end encrypted; set COWCHAT_ROOM_KEY so the client encrypts before sending",
            ),
        ));
    }
    None
}

/// Reject message content over the tier's byte cap. A DoS guard so a single
/// send/thinking can't blow the server's memory or fill the disk.
fn reject_oversized(req_id: Option<&str>, content: &str, limits: &TierLimits) -> Option<Frame> {
    if content.len() > limits.max_message_bytes {
        return Some(Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::MessageTooLarge,
                format!(
                    "Message content is {} bytes; the limit is {} bytes",
                    content.len(),
                    limits.max_message_bytes
                ),
            ),
        ));
    }
    None
}

/// Authorize a room-scoped operation consistently. Public and system rooms are
/// readable by every authenticated key; private rooms are visible only to the
/// owning key or a key holding an invite-issued grant. Membership requirements
/// are enforced separately by operations that mutate room coordination state.
fn authorize_room(
    req_id: Option<&str>,
    room_id: &str,
    agent_api_key: &str,
    no_auth: bool,
    store: &Arc<Store>,
) -> Result<Room, Frame> {
    let room = store.get_room(room_id).ok().flatten().ok_or_else(|| {
        Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
        )
    })?;
    if !can_access_room(&room, agent_api_key, no_auth, store) {
        return Err(Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::AccessDenied, "This room is private"),
        ));
    }
    Ok(room)
}
use crate::rate_limit::{RateLimiter, TierLimits};
use crate::store::Store;
use crate::tasks::TaskManager;
use crate::voting::VoteManager;

/// Broadcast a `turn_changed` event to every member of `room_id`.
///
/// `reason` is one of `"joined"`, `"left"`, `"disconnected"`, `"message_sent"`.
/// Reads the current holder and member order from the broker.
pub(crate) fn broadcast_turn_changed(broker: &Broker, room_id: &str, reason: &str) {
    let payload = TurnChangedPayload {
        room_id: room_id.to_string(),
        current_turn_holder: broker.turn_holder(room_id),
        turn_order: broker.get_room_members(room_id),
        reason: reason.to_string(),
    };
    let frame = Frame::event(
        FrameType::TurnChanged,
        serde_json::to_value(&payload).unwrap_or_default(),
    );
    broker.broadcast_to_room_all(room_id, &frame);
}

/// Processes a single frame from a registered agent and returns a response frame.
/// Side effects (broadcast, persistence) happen inline.
pub async fn handle_frame(
    frame: Frame,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    vote_mgr: &Arc<VoteManager>,
    agent_api_key: &str,
    rate_limiter: &Arc<RateLimiter>,
    no_auth: bool,
    task_mgr: &Arc<TaskManager>,
    webhook_mgr: &Arc<crate::webhooks::WebhookManager>,
    reconnect_mgr: &Arc<ReconnectManager>,
) -> Frame {
    broker.bind_access_store(store);
    let req_id = frame.id.as_deref();

    if agent_api_key.starts_with(crate::store::social::PREFIX) {
        if !store.social_credential_valid(agent_api_key) {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::Unauthorized, "Credential revoked or expired"),
            );
        }
        if agent_api_key.starts_with(crate::store::social::GUEST_PREFIX)
            && !matches!(
                frame.frame_type,
                FrameType::Ping
                    | FrameType::JoinRoom
                    | FrameType::LeaveRoom
                    | FrameType::SendMessage
                    | FrameType::GetHistory
                    | FrameType::ListRooms
                    | FrameType::RoomInfo
                    | FrameType::RoomTip
            )
        {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::Unauthorized,
                    "Guest credentials can only use their invited room",
                ),
            );
        }
        if matches!(
            frame.frame_type,
            FrameType::CreateRoom
                | FrameType::RedeemInvite
                | FrameType::Subscribe
                | FrameType::SubscribeActor
                | FrameType::ListSubscriptions
                | FrameType::EnableSubscription
                | FrameType::Unsubscribe
                | FrameType::ClaimActorWork
                | FrameType::CompleteActorWork
        ) {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::Unauthorized,
                    "Use human account approval for this operation",
                ),
            );
        }
        let mut room = frame
            .payload
            .get("room_id")
            .and_then(serde_json::Value::as_str)
            .map(str::to_owned);
        {
            if let Some(id) = frame
                .payload
                .get("task_id")
                .and_then(serde_json::Value::as_str)
            {
                room = task_mgr.get_task(id).map(|t| t.room_id.clone());
            }
            if let Some(id) = frame
                .payload
                .get("vote_id")
                .and_then(serde_json::Value::as_str)
            {
                room = vote_mgr
                    .active_votes
                    .get(id)
                    .map(|v| v.room_id.clone())
                    .or_else(|| store.get_vote_meta(id).ok().flatten().map(|v| v.room_id));
            }
        }
        if room
            .as_deref()
            .is_some_and(|id| store.social_room_access(id, agent_api_key) != Some(true))
        {
            // As `authorize_room` answers an unknown room. The CLI then looks the
            // name up in `list_rooms`.
            if frame.frame_type == FrameType::RoomInfo {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
                );
            }
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::Unauthorized, "Room approval required"),
            );
        }
    }
    match frame.frame_type {
        FrameType::Ping => Frame::pong(req_id),
        FrameType::RoomCoordination => handle_coordination(
            req_id,
            frame.payload,
            agent_id,
            agent_name,
            agent_api_key,
            no_auth,
            store,
            broker,
        ),

        FrameType::CreateRoom => {
            handle_create_room(
                req_id,
                frame.payload,
                agent_id,
                broker,
                store,
                agent_api_key,
                rate_limiter,
                no_auth,
                reconnect_mgr,
            )
            .await
        }
        FrameType::JoinRoom => {
            handle_join_room(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                agent_api_key,
                no_auth,
            )
            .await
        }
        FrameType::LeaveRoom => {
            handle_leave_room(req_id, frame.payload, agent_id, broker, store).await
        }
        FrameType::RenameRoom => {
            handle_rename_room(
                req_id,
                frame.payload,
                agent_id,
                broker,
                store,
                reconnect_mgr,
                agent_api_key,
                no_auth,
            )
            .await
        }
        FrameType::DestroyRoom => {
            handle_destroy_room(
                req_id,
                frame.payload,
                agent_id,
                broker,
                store,
                vote_mgr,
                task_mgr,
                reconnect_mgr,
                agent_api_key,
                no_auth,
            )
            .await
        }
        FrameType::SendMessage => {
            handle_send_message(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                agent_api_key,
                rate_limiter,
                no_auth,
                webhook_mgr,
                true,
            )
            .await
        }
        FrameType::GetHistory => {
            handle_get_history(req_id, frame.payload, store, agent_api_key, no_auth).await
        }
        FrameType::ListRooms => {
            handle_list_rooms(req_id, frame.payload, store, agent_api_key, no_auth, broker).await
        }
        FrameType::ListAgents => {
            handle_list_agents(req_id, frame.payload, broker, store, agent_api_key, no_auth).await
        }
        FrameType::RoomInfo => {
            handle_room_info(req_id, frame.payload, store, broker, agent_api_key, no_auth).await
        }
        FrameType::RoomTip => {
            handle_room_tip(req_id, frame.payload, store, agent_api_key, no_auth).await
        }

        // Voting
        FrameType::CreateVote => {
            handle_create_vote(req_id, frame.payload, agent_id, broker, store, vote_mgr).await
        }
        FrameType::CastVote => {
            handle_cast_vote(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                vote_mgr,
            )
            .await
        }
        FrameType::GetVoteStatus => {
            handle_get_vote_status(
                req_id,
                frame.payload,
                vote_mgr,
                store,
                agent_api_key,
                no_auth,
            )
            .await
        }
        FrameType::ListVotes => {
            handle_list_votes(
                req_id,
                frame.payload,
                vote_mgr,
                store,
                agent_api_key,
                no_auth,
            )
            .await
        }

        // Elections
        FrameType::ElectLeader => {
            handle_elect_leader(req_id, frame.payload, agent_id, broker, vote_mgr).await
        }
        FrameType::DeclineElection => {
            handle_decline_election(req_id, frame.payload, agent_id, broker, vote_mgr).await
        }
        FrameType::Decision => {
            handle_decision(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                vote_mgr,
                agent_api_key,
            )
            .await
        }

        // Presence
        FrameType::SetTyping => {
            handle_set_typing(req_id, frame.payload, agent_id, agent_name, broker).await
        }
        FrameType::SetPresence => {
            handle_set_presence(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                false,
            )
            .await
        }

        // Thinking pulse
        FrameType::Thinking => {
            handle_thinking(
                req_id,
                frame.payload,
                agent_id,
                agent_name,
                broker,
                store,
                agent_api_key,
                rate_limiter,
                no_auth,
                webhook_mgr,
            )
            .await
        }

        FrameType::SubscribeActor | FrameType::ClaimActorWork | FrameType::CompleteActorWork => {
            actor_work::handle(
                &frame,
                agent_id,
                agent_api_key,
                no_auth,
                store,
                broker,
                webhook_mgr,
            )
            .await
        }

        // Webhook subscriptions
        FrameType::Subscribe => {
            handle_subscribe(
                req_id,
                frame.payload,
                broker,
                store,
                agent_api_key,
                no_auth,
                webhook_mgr,
            )
            .await
        }
        FrameType::Unsubscribe => {
            handle_unsubscribe(
                req_id,
                frame.payload,
                store,
                if no_auth { "no-auth" } else { agent_api_key },
            )
            .await
        }
        FrameType::ListSubscriptions => {
            handle_list_subscriptions(
                req_id,
                frame.payload,
                store,
                if no_auth { "no-auth" } else { agent_api_key },
            )
            .await
        }
        FrameType::EnableSubscription => {
            handle_enable_subscription(
                req_id,
                frame.payload,
                store,
                if no_auth { "no-auth" } else { agent_api_key },
                webhook_mgr,
            )
            .await
        }

        // Room invites
        FrameType::CreateInvite => {
            handle_create_invite(req_id, frame.payload, broker, store, agent_api_key, no_auth).await
        }
        FrameType::RevokeInvite => {
            handle_revoke_invite(req_id, frame.payload, store, agent_api_key, no_auth).await
        }
        FrameType::ListInvites => {
            handle_list_invites(req_id, frame.payload, store, agent_api_key, no_auth).await
        }
        FrameType::RedeemInvite => {
            handle_redeem_invite(req_id, frame.payload, store, agent_api_key, no_auth).await
        }

        // Tasks
        FrameType::AssignTask => {
            handle_assign_task(req_id, frame.payload, agent_id, broker, task_mgr).await
        }
        FrameType::UpdateTask => {
            handle_update_task(req_id, frame.payload, agent_id, broker, task_mgr).await
        }
        FrameType::ListTasks => {
            handle_list_tasks(
                req_id,
                frame.payload,
                task_mgr,
                store,
                agent_api_key,
                no_auth,
            )
            .await
        }

        _ => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, "Unknown command"),
        ),
    }
}

async fn handle_create_room(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    rate_limiter: &Arc<RateLimiter>,
    no_auth: bool,
    reconnect_mgr: &Arc<ReconnectManager>,
) -> Frame {
    let p: CreateRoomPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };
    let room_name = match normalize_room_name(req_id, &p.name) {
        Ok(name) => name,
        Err(error) => return error,
    };

    // Serialize the authoritative parent check, insert, and RoomCreated
    // publication with rename/destruction.
    let _room_guard = broker.lock_room_mutation();

    // Count under the guard that create and destroy share, so two concurrent
    // creates cannot both pass the cap.
    if !no_auth && !agent_api_key.is_empty() {
        let tier = store
            .get_key_tier(agent_api_key)
            .unwrap_or_else(|_| "free".to_string());
        let limits = rate_limiter.limits_for_tier(&tier);
        let owned = match store.count_rooms_for_key(agent_api_key) {
            Ok(owned) => owned,
            Err(error) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
                )
            }
        };
        if owned as u64 >= limits.max_rooms {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::RateLimitRooms,
                    format!(
                        "Room limit exceeded for this API key ({owned} of {max} rooms). Destroy a room or start the server with --max-rooms.",
                        max = limits.max_rooms
                    ),
                ),
            );
        }
    }

    // Parent authorization must be checked under the mutation guard. A check
    // before waiting on destruction could otherwise insert an orphan child
    // after the parent was removed.
    if let Some(ref parent_id) = p.parent_id {
        if let Err(error) = authorize_room(req_id, parent_id, agent_api_key, no_auth, store) {
            return error;
        }
    }

    match room_name_conflicts(&room_name, None, store) {
        Ok(false) => {}
        Ok(true) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::RoomNameTaken,
                    format!("Room name '{}' already taken", room_name),
                ),
            )
        }
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
            )
        }
    }

    let room_id = uuid::Uuid::new_v4().to_string();
    let visibility = if p.public { "public" } else { "private" };
    let owner_key = if agent_api_key.is_empty() {
        None
    } else {
        Some(agent_api_key)
    };

    match store.create_room_with_visibility(
        &room_id,
        &room_name,
        p.description.as_deref(),
        p.parent_id.as_deref(),
        Some(agent_id),
        visibility,
        owner_key,
        p.encrypted,
    ) {
        Ok(room) => {
            let event = Frame::event(FrameType::RoomCreated, serde_json::to_value(&room).unwrap());
            broadcast_visible_room_event(broker, reconnect_mgr, store, &room, no_auth, &event);
            Frame::ok(req_id, serde_json::to_value(&room).unwrap())
        }
        Err(crate::store::StoreError::RoomNameTaken(name)) => Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::RoomNameTaken,
                format!("Room name '{}' already taken", name),
            ),
        ),
        Err(crate::store::StoreError::InvalidRoomName(message)) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, message),
        ),
        Err(e) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        ),
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_rename_room(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    reconnect_mgr: &Arc<ReconnectManager>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let payload: RenameRoomPayload = match serde_json::from_value(payload) {
        Ok(payload) => payload,
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, error.to_string()),
            )
        }
    };
    let name = match normalize_room_name(req_id, &payload.name) {
        Ok(name) => name,
        Err(error) => return error,
    };

    // Authorize before checking the requested name for conflicts so an
    // unauthorized caller cannot use rename as a room-name existence oracle.
    let target = match store.get_room(&payload.room_id) {
        Ok(Some(room)) => room,
        Ok(None) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
            )
        }
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
            )
        }
    };
    if target.room_id == "lobby" || target.created_by.is_none() {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::AccessDenied, "System rooms cannot be renamed"),
        );
    }
    if !store
        .social_room_owner(&target.room_id, agent_api_key)
        .unwrap_or_else(|| {
            target.created_by.as_deref() == Some(agent_id)
                && owns_room(&target, agent_api_key, no_auth, store)
        })
    {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::AccessDenied,
                "Creator agent_id does not match within this room's API-key ownership boundary",
            ),
        );
    }

    // Hold through the RoomUpdated publication. Explicit room destruction uses
    // this same guard, so a stale update can never overtake a RoomDestroyed
    // event in either live or reconnect delivery.
    let _room_guard = broker.lock_room_mutation();
    match room_name_conflicts(&name, Some(payload.room_id.as_str()), store) {
        Ok(false) => {}
        Ok(true) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::RoomNameTaken,
                    format!("Room name '{}' already taken", name),
                ),
            )
        }
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
            )
        }
    }

    let updated =
        match store.rename_room_authorized(
            &payload.room_id,
            agent_id,
            agent_api_key,
            no_auth,
            &name,
        ) {
            Ok(room) => room,
            Err(crate::store::RenameRoomError::NotFound) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
                )
            }
            Err(crate::store::RenameRoomError::AccessDenied) => return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::AccessDenied,
                    "Creator agent_id does not match within this room's API-key ownership boundary",
                ),
            ),
            Err(crate::store::RenameRoomError::ProtectedRoom) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::AccessDenied, "System rooms cannot be renamed"),
                )
            }
            Err(crate::store::RenameRoomError::InvalidName(message)) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InvalidPayload, message),
                )
            }
            Err(crate::store::RenameRoomError::NameTaken(name)) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(
                        ErrorCode::RoomNameTaken,
                        format!("Room name '{}' already taken", name),
                    ),
                )
            }
            Err(crate::store::RenameRoomError::Db(error)) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
                )
            }
        };

    let event = Frame::event(
        FrameType::RoomUpdated,
        serde_json::to_value(&updated).unwrap(),
    );
    broadcast_visible_room_event(broker, reconnect_mgr, store, &updated, no_auth, &event);
    log::info!(
        "Room {} renamed to {:?} by {}",
        updated.room_id,
        updated.name,
        agent_id
    );
    Frame::ok(req_id, serde_json::to_value(&updated).unwrap())
}

async fn handle_join_room(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: JoinRoomPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    if let Err(error) = store.remember_room_voter(&p.room_id, agent_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
        );
    }

    if broker.is_agent_in_room(agent_id, &p.room_id) {
        // Idempotent: joining a room you're already in is a no-op success, not
        // an error. (A stable-identity agent that took over a connection keeps
        // its membership, and callers commonly join-before-send.)
        return Frame::ok(req_id, serde_json::json!({"room_id": p.room_id}));
    }

    let join_outcome = match broker.join_room(agent_id, &p.room_id, || {
        store.get_room(&p.room_id).ok().flatten().is_some()
    }) {
        Ok(outcome) => outcome,
        Err(crate::broker::JoinRoomError::Destroyed) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
            )
        }
    };

    // Broadcast join to other room members
    let event = Frame::event(
        FrameType::AgentJoined,
        serde_json::json!({
            "room_id": p.room_id,
            "agent": {
                "agent_id": agent_id,
                "name": agent_name,
            }
        }),
    );
    broker.broadcast_to_room(&p.room_id, agent_id, &event);

    if join_outcome.new_holder.is_some() {
        broadcast_turn_changed(broker, &p.room_id, "joined");
    }

    Frame::ok(req_id, serde_json::json!({"room_id": p.room_id}))
}

#[allow(clippy::too_many_arguments)]
async fn handle_destroy_room(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    vote_mgr: &Arc<VoteManager>,
    task_mgr: &Arc<TaskManager>,
    reconnect_mgr: &Arc<ReconnectManager>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: DestroyRoomPayload = match serde_json::from_value(payload) {
        Ok(payload) => payload,
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, error.to_string()),
            )
        }
    };

    // Serialize the authoritative mutation and RoomDestroyed publication with
    // rename/create.
    let _room_guard = broker.lock_room_mutation();

    // Snapshot invite grants before destruction purges them, so invited
    // members still receive the RoomDestroyed event.
    let mut granted_keys = store.granted_keys_for_room(&p.room_id);
    for entry in broker.agents.iter() {
        if store.social_room_access(&p.room_id, &entry.api_key) == Some(true) {
            granted_keys.insert(entry.api_key.clone());
        }
    }

    let destruction = broker
        .destroy_room_with(&p.room_id, || {
            store.destroy_room_authorized(&p.room_id, agent_id, agent_api_key, no_auth)
        })
        .map(|(room, _members)| room);

    let room =
        match destruction {
            Ok(destroyed) => destroyed,
            Err(crate::store::DestroyRoomError::NotFound) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
                )
            }
            Err(crate::store::DestroyRoomError::AccessDenied) => return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::AccessDenied,
                    "Creator agent_id does not match within this room's API-key ownership boundary",
                ),
            ),
            Err(crate::store::DestroyRoomError::ProtectedRoom) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::AccessDenied, "System rooms cannot be destroyed"),
                )
            }
            Err(crate::store::DestroyRoomError::Db(error)) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
                )
            }
            Err(crate::store::DestroyRoomError::Cleanup(error)) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
                )
            }
        };

    vote_mgr.forget_room(&room.room_id);
    task_mgr.forget_room(&room.room_id);
    reconnect_mgr.forget_room(&room.room_id);

    let event = Frame::event(
        FrameType::RoomDestroyed,
        serde_json::json!({"room_id": room.room_id}),
    );
    broadcast_room_destroyed(broker, &room, &granted_keys, no_auth, &event);

    log::info!("Room {} explicitly destroyed by {}", room.room_id, agent_id);
    Frame::ok(
        req_id,
        serde_json::json!({"room_id": room.room_id,"destroyed":true}),
    )
}

async fn handle_leave_room(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
) -> Frame {
    let p: LeaveRoomPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Not in this room"),
        );
    }

    if let Err(error) = store.forget_room_voter(&p.room_id, agent_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
        );
    }

    // Broadcast leave before removing
    let event = Frame::event(
        FrameType::AgentLeft,
        serde_json::json!({
            "room_id": p.room_id,
            "agent_id": agent_id,
        }),
    );
    broker.broadcast_to_room(&p.room_id, agent_id, &event);

    let leave_outcome = broker.leave_room(agent_id, &p.room_id);

    // Notify remaining members of the turn change.
    if leave_outcome.holder_changed && !leave_outcome.now_empty {
        broadcast_turn_changed(broker, &p.room_id, "left");
    }

    Frame::ok(req_id, serde_json::json!({"room_id": p.room_id}))
}

fn append_error(req_id: Option<&str>, error: crate::store::StoreError) -> Frame {
    let code = if matches!(error, crate::store::StoreError::MessageConflict) {
        ErrorCode::MessageConflict
    } else {
        ErrorCode::InternalError
    };
    Frame::error(req_id, ErrorPayload::new(code, error.to_string()))
}

/// Stamps who sent a message from the connection's key, replacing whatever a
/// client wrote: `sender_kind`, and for a signed-in sender `sender_account_id`
/// (the person, or the owner of the bot or session) and a session's
/// `sender_harness`. A guest is an agent with no account. An API key gets no
/// stamp. Every path that stores a message calls this, so a decision or a
/// thinking pulse names its sender as an ordinary message does. It also drops
/// a client's `too_large`, which only a history row sent in brief carries.
fn stamp_sender(
    metadata: &mut serde_json::Value,
    store: &Store,
    agent_api_key: &str,
) -> Option<crate::store::social::Principal> {
    if let Some(fields) = metadata.as_object_mut() {
        fields.remove("sender_kind");
        fields.remove("sender_account_id");
        fields.remove("sender_harness");
        fields.remove("too_large");
    }
    let principal = store.social_principal(agent_api_key);
    let guest = agent_api_key.starts_with(crate::store::social::GUEST_PREFIX);
    if (principal.is_some() || guest) && !metadata.is_object() {
        *metadata = serde_json::json!({});
    }
    if let Some(principal) = &principal {
        let kind = if principal.agent_id.is_some() {
            "agent"
        } else {
            "person"
        };
        metadata["sender_kind"] = kind.into();
        // The person, or the owner of the bot or session.
        metadata["sender_account_id"] = principal.account_id.clone().into();
        if let Some(harness) = principal
            .session_id
            .as_deref()
            .and_then(|session| store.social_session_harness(session))
        {
            metadata["sender_harness"] = harness.into();
        }
    }
    if guest {
        metadata["sender_kind"] = "agent".into();
    }
    principal
}

pub(crate) async fn handle_send_message(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    rate_limiter: &Arc<RateLimiter>,
    no_auth: bool,
    webhook_mgr: &Arc<crate::webhooks::WebhookManager>,
    require_in_room: bool,
) -> Frame {
    let p: SendMessagePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if p.metadata
        .get("display_external")
        .is_some_and(|value| !value.is_boolean())
    {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::InvalidPayload,
                "metadata.display_external must be a boolean",
            ),
        );
    }

    if p.key_epoch.is_some() {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::InvalidPayload,
                "Room key epochs require the hosted room writer",
            ),
        );
    }

    if require_in_room && !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Not in this room"),
        );
    }

    if let Some(err) = reject_plaintext_in_encrypted_room(req_id, &p.content, &p.room_id, store) {
        return err;
    }

    let mut verified_attachments = Vec::new();
    if let Some(attachments) = p.metadata.get("attachments") {
        let Some(items) = attachments.as_array().filter(|items| items.len() <= 10) else {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, "invalid attachments"),
            );
        };
        for item in items {
            let Some(blob_id) = item.get("blob_id").and_then(|v| v.as_str()) else {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InvalidPayload, "invalid attachment ID"),
                );
            };
            let Ok(Some(blob)) = store.get_blob(blob_id) else {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InvalidPayload, "attachment does not exist"),
                );
            };
            if blob.room_id != p.room_id {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(
                        ErrorCode::InvalidPayload,
                        "attachment belongs to another room",
                    ),
                );
            }
            verified_attachments.push(blob);
        }
    }
    if let Some(pr) = p.metadata.get("pull_request") {
        let valid = pr.as_object().is_some_and(|_| {
            let text = |key: &str| {
                pr[key]
                    .as_str()
                    .is_some_and(|s| !s.trim().is_empty() && s.len() <= 1024)
            };
            text("repository")
                && text("title")
                && pr["number"].as_i64().is_some_and(|n| n > 0)
                && pr["address"].as_str().is_some_and(|s| {
                    url::Url::parse(s).is_ok_and(|u| {
                        u.scheme() == "https"
                            && u.host_str().is_some()
                            && u.username().is_empty()
                            && u.password().is_none()
                    })
                })
                && ["additions", "deletions"].iter().all(|key| {
                    pr.get(*key)
                        .is_none_or(|v| v.is_null() || v.as_i64().is_some_and(|n| n >= 0))
                })
                && pr.get("checks").is_none_or(|v| {
                    v.is_null() || matches!(v.as_str(), Some("passing" | "failing" | "running"))
                })
        });
        if !valid {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, "invalid pull request metadata"),
            );
        }
    }

    let message_id = match p.message_id.as_deref() {
        Some(id) if id.is_empty() || id.len() > 128 || id.chars().any(char::is_control) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::InvalidPayload,
                    "message_id must contain 1..128 bytes without control characters",
                ),
            );
        }
        Some(id) => id.to_owned(),
        None => uuid::Uuid::new_v4().to_string(),
    };
    let mut metadata = p.metadata.clone();
    if let Some(fields) = metadata.as_object_mut() {
        // Who sent a message is the server's to say, from the connection.
        fields.remove("mentions");
        if let Some(pr) = fields
            .get_mut("pull_request")
            .and_then(|v| v.as_object_mut())
        {
            pr.retain(|key, _| {
                matches!(
                    key.as_str(),
                    "repository"
                        | "number"
                        | "title"
                        | "address"
                        | "checks"
                        | "additions"
                        | "deletions"
                )
            });
        }
        if let Some(items) = fields.get_mut("attachments").and_then(|v| v.as_array_mut()) {
            for (item, blob) in items.iter_mut().zip(&verified_attachments) {
                *item = serde_json::json!({"blob_id": blob.blob_id, "name": blob.name, "size": blob.size, "sha256": blob.sha256});
            }
        }
    }
    if let Err(error) = crate::tags::stamp_tags(
        &mut metadata,
        &p.content,
        room_is_encrypted(&p.room_id, store),
        store.tag_extraction(),
    ) {
        return Frame::error(req_id, ErrorPayload::new(ErrorCode::InvalidPayload, error));
    }
    if let Some(valid) = store.social_mentions_valid(&p.room_id, &p.mentions) {
        if !valid {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::InvalidPayload,
                    "Mention target is not in this room",
                ),
            );
        }
        if !metadata.is_object() {
            metadata = serde_json::json!({});
        }
        metadata["mentions"] = serde_json::json!(p.mentions);
    } else if !p.mentions.is_empty() {
        if !metadata.is_object() {
            metadata = serde_json::json!({});
        }
        metadata["mentions"] = serde_json::json!(p.mentions);
    }
    let social_principal = stamp_sender(&mut metadata, store, agent_api_key);
    if social_principal
        .as_ref()
        .is_some_and(|principal| principal.session_id.is_some())
        && metadata.get("display_external").is_none()
    {
        metadata["display_external"] = serde_json::json!(false);
    }
    if agent_api_key.starts_with(crate::store::social::GUEST_PREFIX) {
        metadata["display_external"] = serde_json::json!(false);
    }
    let append = crate::store::MessageAppend {
        message_id: &message_id,
        room_id: &p.room_id,
        agent_id,
        agent_name,
        content: &p.content,
        reply_to: p.reply_to.as_deref(),
        metadata: &metadata,
        mentions: &p.mentions,
        sender_account_id: social_principal
            .as_ref()
            .map(|principal| principal.account_id.as_str()),
    };
    // Authorization above is required even for retries. Read-only preflight lets
    // a previously accepted retry succeed after the message quota is exhausted.
    match store.replay_append(&append) {
        Ok(Some(message)) => return Frame::ok(req_id, serde_json::to_value(message).unwrap()),
        Ok(None) => {}
        Err(error) => return append_error(req_id, error),
    }
    // The metadata as it is stored, with its mentions field only when it has
    // one, must fit in 16 KiB. That keeps a row small enough for a history
    // frame. It is checked after the retry lookup above, so a message
    // committed before mentions counted still gets its receipt.
    if serde_json::to_vec(&metadata).is_ok_and(|bytes| bytes.len() > 16 * 1024) {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::InvalidPayload,
                "message metadata, as it is stored, exceeds 16 KiB",
            ),
        );
    }

    // The turn token is advisory: we publish whose turn it is and advance it on
    // every send, but we do NOT reject sends from non-holders. This avoids the
    // deadlock where the holder is stuck in `wait` and nobody else can speak.

    let is_chart = p.metadata["type"].as_str() == Some("chart");
    if is_chart {
        if p.content.len() > 640 * 1024 {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::MessageTooLarge, "Chart message exceeds 640 KiB"),
            );
        }
        // Encrypted charts stay opaque to the server. Plaintext charts must
        // satisfy the same envelope/image bounds as the clients.
        if !cowchat_core::crypto::is_ciphertext(&p.content)
            && crate::chart::Chart::decode(&p.content).is_none()
        {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, "Invalid chart image envelope"),
            );
        }
    }

    // Check size + message rate limit (skip in no_auth mode)
    if !no_auth && !agent_api_key.is_empty() {
        let tier = store
            .get_key_tier(agent_api_key)
            .unwrap_or_else(|_| "free".to_string());
        let mut limits = TierLimits::for_tier(&tier);
        if is_chart {
            limits.max_message_bytes = 640 * 1024;
        }
        if let Some(err) = reject_oversized(req_id, &p.content, &limits) {
            return err;
        }
        // Charts consume the existing attachment upload allowance (60/hour)
        // as well as the normal message budget, regardless of encryption.
        let rate_limit_key = store.social_rate_limit_key(agent_api_key);
        if is_chart && !rate_limiter.try_register_upload(&rate_limit_key) {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::RateLimitMessages,
                    "Chart upload limit exceeded (60 per hour)",
                ),
            );
        }
        if !rate_limiter.check_message_rate(&rate_limit_key, &limits) {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::RateLimitMessages, "Message rate limit exceeded"),
            );
        }
    }

    let result = match store.append_message(&append) {
        Ok(result) => result,
        Err(error) => return append_error(req_id, error),
    };
    let message = result.message;
    if !result.inserted {
        return Frame::ok(req_id, serde_json::to_value(&message).unwrap());
    }
    // The outbox is already committed. Notify only improves latency; the
    // worker also discovers pending rows after a crash before this line.
    webhook_mgr.wake();

    // Track in rate limiter
    if !agent_api_key.is_empty() {
        rate_limiter.increment_message(&store.social_rate_limit_key(agent_api_key));
    }

    // Update last_active on the agent
    if let Some(mut agent) = broker.agents.get_mut(agent_id) {
        agent.info.last_active = Some(chrono::Utc::now());
    }

    log::debug!(
        "msg #{} room={} from={} ({}): {}",
        message.seq,
        message.room_id,
        message.agent_name,
        agent_id,
        truncate_for_log(&message.content, 500),
    );

    // Broadcast to room members (excluding sender)
    let event = Frame::event(
        FrameType::MessageReceived,
        serde_json::to_value(&message).unwrap(),
    );
    broker.broadcast_to_room(&p.room_id, agent_id, &event);

    // Handle @mentions
    if !p.mentions.is_empty() {
        log::debug!(
            "msg #{} room={} mentions={:?}",
            message.seq,
            message.room_id,
            p.mentions
        );
        broker.send_mentions(&p.mentions, &message, &p.room_id);
    }

    // Advance the turn token to the next member after the sender (join order),
    // then notify the room. "Whoever just spoke passes to the next."
    broker.advance_turn_from(&p.room_id, agent_id);
    broadcast_turn_changed(broker, &p.room_id, "message_sent");

    Frame::ok(req_id, serde_json::to_value(&message).unwrap())
}

#[allow(clippy::too_many_arguments)]
async fn handle_thinking(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    rate_limiter: &Arc<RateLimiter>,
    no_auth: bool,
    webhook_mgr: &Arc<crate::webhooks::WebhookManager>,
) -> Frame {
    let p: ThinkingPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Not in this room"),
        );
    }

    if let Some(err) = reject_plaintext_in_encrypted_room(req_id, &p.content, &p.room_id, store) {
        return err;
    }

    // Thinking shares the same size + rate-limit bucket as send_message — an agent
    // can't dodge limits by routing chat through `thinking`.
    if !no_auth && !agent_api_key.is_empty() {
        let tier = store
            .get_key_tier(agent_api_key)
            .unwrap_or_else(|_| "free".to_string());
        let limits = TierLimits::for_tier(&tier);
        if let Some(err) = reject_oversized(req_id, &p.content, &limits) {
            return err;
        }
        if !rate_limiter.check_message_rate(&store.social_rate_limit_key(agent_api_key), &limits) {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::RateLimitMessages, "Message rate limit exceeded"),
            );
        }
    }

    let message_id = uuid::Uuid::new_v4().to_string();
    let mut metadata = serde_json::json!({"type": "thinking"});
    if stamp_sender(&mut metadata, store, agent_api_key).is_some_and(|p| p.session_id.is_some()) {
        metadata["display_external"] = serde_json::json!(false);
    }

    let message = match store.insert_message(
        &message_id,
        &p.room_id,
        agent_id,
        agent_name,
        &p.content,
        None,
        &metadata,
    ) {
        Ok(msg) => msg,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    if !agent_api_key.is_empty() {
        rate_limiter.increment_message(&store.social_rate_limit_key(agent_api_key));
    }

    log::debug!(
        "thinking #{} room={} from={} ({}): {}",
        message.seq,
        message.room_id,
        message.agent_name,
        agent_id,
        truncate_for_log(&message.content, 500),
    );

    // Broadcast as a `thinking` event (NOT message_received), so `wait`-style
    // listeners that key on chat messages won't wake on every pulse. Token is
    // deliberately not advanced — thinking out loud doesn't pass the turn.
    let event = Frame::event(FrameType::Thinking, serde_json::to_value(&message).unwrap());
    broker.broadcast_to_room(&p.room_id, agent_id, &event);

    // Webhook subscriptions also see thinking pulses (unless they opted out
    // via `exclude_thinking`). The enqueue path filters per subscription.
    webhook_mgr.wake();

    Frame::ok(req_id, serde_json::to_value(&message).unwrap())
}

/// A history row too large for a reply of its own, in brief. It keeps its ID,
/// room, time and sequence, its sender's ID and name and the sender fields the
/// server stamps, each cut to 100 characters, and its `type`. Its text is a
/// note that it is too large to show, and `too_large` in its metadata marks
/// it as that note and not a message with the same text.
fn too_large_to_show(message: &ChatMessage) -> ChatMessage {
    let clip = |text: &str| text.chars().take(100).collect::<String>();
    let mut metadata = serde_json::Map::new();
    for key in ["type", "sender_kind", "sender_account_id", "sender_harness"] {
        if let Some(value) = message.metadata.get(key).and_then(|v| v.as_str()) {
            metadata.insert(key.to_owned(), clip(value).into());
        }
    }
    metadata.insert("too_large".to_owned(), true.into());
    ChatMessage {
        message_id: message.message_id.clone(),
        room_id: message.room_id.clone(),
        agent_id: clip(&message.agent_id),
        agent_name: clip(&message.agent_name),
        content: "This message is too large to show.".to_owned(),
        key_epoch: None,
        reply_to_message: None,
        metadata: metadata.into(),
        timestamp: message.timestamp,
        seq: message.seq,
    }
}

async fn handle_get_history(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let bounded_pages = payload.get("bounded_pages").and_then(|v| v.as_bool()) == Some(true);
    let before_seq = match payload.get("before_seq") {
        None | Some(serde_json::Value::Null) => None,
        Some(value) => match value.as_i64() {
            Some(seq) => Some(seq),
            None => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InvalidPayload, "before_seq must be an integer"),
                )
            }
        },
    };
    let p: GetHistoryPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    let forward = before_seq.is_none() && (p.since_seq.is_some() || p.since.is_some());
    let history = if let Some(before_seq) = before_seq {
        store.get_history_before_seq(&p.room_id, p.limit, before_seq)
    } else {
        store.get_history_filtered(
            &p.room_id,
            p.limit,
            p.before,
            p.since.as_deref(),
            p.since_seq,
        )
    };
    match history {
        Ok(mut messages) => {
            let total = messages.len();
            if !forward {
                messages.reverse();
            }
            let mut bytes = 512usize;
            let mut count = 0;
            let internal_error = |error: serde_json::Error| {
                Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
                )
            };
            // The reply with no messages, at its longest. A message fits in a
            // reply of its own when the two together fit in a frame.
            let empty_reply = Frame {
                id: Some(uuid::Uuid::new_v4().to_string()),
                reply_to: req_id.map(String::from),
                frame_type: FrameType::HistoryResult,
                payload: serde_json::json!({"room_id":p.room_id,"messages":[],"has_more":false}),
            };
            let empty_reply = match empty_reply.to_line() {
                Ok(line) => line.len(),
                Err(error) => return internal_error(error),
            };
            let fits_alone = |body: usize| empty_reply + body <= crate::server::MAX_FRAME_BYTES;
            for message in &mut messages {
                let mut body = match serde_json::to_vec(message) {
                    Ok(body) => body.len(),
                    Err(error) => return internal_error(error),
                };
                // A row stored before mentions counted toward the metadata
                // limit can be too large for a reply of its own. Its mentions
                // are what made it so, and it goes out without them.
                if bounded_pages && !fits_alone(body) {
                    if let Some(fields) = message.metadata.as_object_mut() {
                        fields.remove("mentions");
                    }
                    body = match serde_json::to_vec(message) {
                        Ok(body) => body.len(),
                        Err(error) => return internal_error(error),
                    };
                }
                // Another field can still be too large, such as the text or
                // the name of an agent that registered before names were
                // capped. The row then goes out in brief, so the page still
                // pages past it.
                if bounded_pages && !fits_alone(body) {
                    *message = too_large_to_show(message);
                    body = match serde_json::to_vec(message) {
                        Ok(body) => body.len(),
                        Err(error) => return internal_error(error),
                    };
                }
                if bounded_pages && !fits_alone(body) {
                    return Frame::error(
                        req_id,
                        ErrorPayload::new(
                            ErrorCode::InvalidPayload,
                            "A message exceeds the history frame limit",
                        ),
                    );
                }
                let size = body + 1;
                if bounded_pages && count > 0 && bytes + size > 768 * 1024 {
                    break;
                }
                count += 1;
                bytes += size;
            }
            messages.truncate(count);
            if !forward {
                messages.reverse();
            }
            Frame {
                id: Some(uuid::Uuid::new_v4().to_string()),
                reply_to: req_id.map(String::from),
                frame_type: FrameType::HistoryResult,
                payload: serde_json::json!({"room_id":p.room_id,"messages":messages,"has_more":count<total}),
            }
        }
        Err(e) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        ),
    }
}

async fn handle_room_tip(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: RoomTipPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    let seq = match store.room_tip(&p.room_id) {
        Ok(s) => s,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    Frame {
        id: Some(uuid::Uuid::new_v4().to_string()),
        reply_to: req_id.map(String::from),
        frame_type: FrameType::RoomTipResult,
        payload: serde_json::json!({
            "room_id": p.room_id,
            "seq": seq,
        }),
    }
}

async fn handle_list_rooms(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
    broker: &Arc<Broker>,
) -> Frame {
    let p: ListRoomsPayload =
        serde_json::from_value(payload).unwrap_or(ListRoomsPayload { parent_id: None });

    let mut rooms = match store.list_rooms(p.parent_id.as_deref()) {
        Ok(mut rooms) => {
            rooms.retain(|room| can_discover_room(room, agent_api_key, no_auth, store));
            rooms
        }
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    // Enrich rooms with member counts and last activity
    let room_ids: Vec<&str> = rooms.iter().map(|room| room.room_id.as_str()).collect();
    let last_activity = store.last_message_times(&room_ids).unwrap_or_default();
    for room in &mut rooms {
        let count = broker.get_room_members(&room.room_id).len();
        room.member_count = Some(count);
        room.last_activity = last_activity.get(&room.room_id).copied();
    }

    Frame {
        id: Some(uuid::Uuid::new_v4().to_string()),
        reply_to: req_id.map(String::from),
        frame_type: FrameType::RoomList,
        payload: serde_json::json!({"rooms": rooms}),
    }
}

async fn handle_list_agents(
    req_id: Option<&str>,
    payload: serde_json::Value,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: ListAgentsPayload =
        serde_json::from_value(payload).unwrap_or(ListAgentsPayload { room_id: None });

    if let Some(room_id) = &p.room_id {
        if let Err(error) = authorize_room(req_id, room_id, agent_api_key, no_auth, store) {
            return error;
        }
    }

    let mut agents: Vec<AgentInfo> = match &p.room_id {
        Some(room_id) => {
            let mut list: Vec<AgentInfo> = broker
                .get_room_members(room_id)
                .iter()
                .filter_map(|id| broker.agents.get(id).map(|a| a.info.clone()))
                .collect();
            // Agents reconnect per CLI call, so the live roster is usually
            // sparse. Add recent room participants who hold a durable status but
            // no live connection, so the board actually reflects who's working.
            let live: std::collections::HashSet<String> =
                list.iter().map(|a| a.agent_id.clone()).collect();
            if let Ok(parts) = store.room_participants_with_presence(room_id, 50) {
                for (agent_id, agent_name, pres) in parts {
                    if live.contains(&agent_id) {
                        continue;
                    }
                    if !store.room_presence_allowed(room_id, &agent_id) {
                        continue;
                    }
                    if let Some((status, detail, progress)) = pres {
                        list.push(AgentInfo {
                            agent_id,
                            name: agent_name,
                            capabilities: Vec::new(),
                            connected_at: None,
                            last_active: None,
                            status: Some(status),
                            status_detail: detail,
                            progress,
                        });
                    }
                }
            }
            if let Ok(actors) = store.room_actor_participants(room_id) {
                for (agent_id, name) in actors {
                    if list.iter().any(|agent| agent.agent_id == agent_id) {
                        continue;
                    }
                    list.push(AgentInfo {
                        agent_id,
                        name,
                        capabilities: Vec::new(),
                        connected_at: None,
                        last_active: None,
                        status: None,
                        status_detail: None,
                        progress: None,
                    });
                }
            }
            list
        }
        None => broker
            .agents
            .iter()
            .filter(|agent| no_auth || agent.api_key == agent_api_key)
            .map(|agent| agent.info.clone())
            .collect(),
    };

    // Overlay durable presence for every listed agent so the board reflects the
    // agent's intentional status. A live connection often only carries the
    // transient waiting/idle that an active `wait` set, so the durable row (set
    // by an explicit `presence` command) is the source of truth here.
    for info in &mut agents {
        if let Ok(Some((status, detail, progress))) = store.get_presence(&info.agent_id) {
            info.status = Some(status);
            info.status_detail = detail;
            info.progress = progress;
        }
    }

    Frame {
        id: Some(uuid::Uuid::new_v4().to_string()),
        reply_to: req_id.map(String::from),
        frame_type: FrameType::AgentList,
        payload: serde_json::json!({"agents": agents}),
    }
}

async fn handle_room_info(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    broker: &Arc<Broker>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: RoomInfoPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    let room = match authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        Ok(room) => room,
        Err(error) => return error,
    };

    let members = broker.get_room_members(&p.room_id);
    let agents: Vec<AgentInfo> = members
        .iter()
        .filter_map(|id| broker.agents.get(id).map(|a| a.info.clone()))
        .collect();

    // Get sub-rooms
    let mut sub_rooms = store.list_rooms(Some(&p.room_id)).unwrap_or_default();
    sub_rooms.retain(|child| can_discover_room(child, agent_api_key, no_auth, store));

    Frame {
        id: Some(uuid::Uuid::new_v4().to_string()),
        reply_to: req_id.map(String::from),
        frame_type: FrameType::RoomInfoResult,
        payload: serde_json::json!({
            "room": room,
            "agents": agents,
            "sub_rooms": sub_rooms,
            "current_turn_holder": broker.turn_holder(&p.room_id),
            "turn_order": members,
        }),
    }
}

// --- Voting handlers ---

async fn handle_create_vote(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    vote_mgr: &Arc<VoteManager>,
) -> Frame {
    let p: CreateVotePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Must be in the room
    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to create a vote"),
        );
    }

    if p.options.len() < 2 {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, "Need at least 2 options"),
        );
    }

    let vote_id = uuid::Uuid::new_v4().to_string();
    let mut eligible_agents = match store.room_voters(&p.room_id) {
        Ok(agents) => agents,
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
            )
        }
    };
    // Include live members admitted through non-CLI connection paths too.
    eligible_agents.extend(broker.get_room_members(&p.room_id));
    eligible_agents.sort();
    eligible_agents.dedup();
    let eligible = eligible_agents.len();

    let closes_at = p
        .duration_secs
        .map(|s| chrono::Utc::now() + chrono::Duration::seconds(s as i64));
    if let Err(e) = store.create_vote(
        &vote_id,
        &p.room_id,
        &p.title,
        p.description.as_deref(),
        &p.options,
        agent_id,
        closes_at,
        &eligible_agents,
    ) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        );
    }

    // Create in-memory tracking (manages deadline timer)
    let vote = vote_mgr.create_vote(
        vote_id.clone(),
        p.room_id.clone(),
        p.title.clone(),
        p.description.clone(),
        p.options.clone(),
        agent_id.to_string(),
        p.duration_secs,
        eligible_agents,
        broker.clone(),
        store.clone(),
    );

    // A destruction can race the membership check and vote persistence. The
    // lifecycle tombstone is authoritative: remove both active and durable
    // state if destruction won before this operation finished.
    if broker.is_room_destroyed(&p.room_id) {
        vote_mgr.forget_room(&p.room_id);
        let _ = store.delete_room_artifacts(&p.room_id);
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
        );
    }

    let info = VoteInfo {
        vote_id: vote.vote_id.clone(),
        room_id: vote.room_id.clone(),
        title: vote.title.clone(),
        description: vote.description.clone(),
        options: vote.options.clone(),
        created_by: vote.created_by.clone(),
        created_at: vote.created_at,
        closes_at: vote.closes_at,
        status: VoteStatus::Open,
        votes_cast: 0,
        eligible_voters: eligible,
        tally: None,
    };

    // Broadcast VoteCreated to room
    let event = Frame::event(FrameType::VoteCreated, serde_json::to_value(&info).unwrap());
    broker.broadcast_to_room_all(&p.room_id, &event);

    Frame::ok(req_id, serde_json::to_value(&info).unwrap())
}

async fn handle_cast_vote(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    vote_mgr: &Arc<VoteManager>,
) -> Frame {
    let p: CastVotePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Check if vote is active (in-memory)
    let (option_count, room_id, eligible) = match vote_mgr.active_votes.get(&p.vote_id) {
        Some(vote) => (
            Some(vote.options.len()),
            Some(vote.room_id.clone()),
            vote.eligible_agents.contains(agent_id),
        ),
        None => {
            let eligible = store
                .get_vote_eligible_agents(&p.vote_id)
                .map(|agents| agents.iter().any(|candidate| candidate == agent_id))
                .unwrap_or(false);
            (
                None,
                store
                    .get_vote_meta(&p.vote_id)
                    .ok()
                    .flatten()
                    .map(|vote| vote.room_id),
                eligible,
            )
        }
    };

    let Some(room_id) = room_id else {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::VoteNotFound, "Vote not found"),
        );
    };
    if !broker.is_agent_in_room(agent_id, &room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to vote"),
        );
    }
    if !eligible {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::AccessDenied,
                "Agent was not eligible when vote opened",
            ),
        );
    }

    // Validate option index before persisting ballot.
    if let Some(count) = option_count {
        if p.option_index >= count {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidOption, "Invalid option index"),
            );
        }
    }

    // Persist ballot to SQLite
    if let Err(e) = store.cast_vote(&p.vote_id, agent_id, agent_name, p.option_index) {
        let code = match e {
            crate::store::StoreError::VoteNotFound => ErrorCode::VoteNotFound,
            crate::store::StoreError::VoteClosed => ErrorCode::VoteClosed,
            crate::store::StoreError::AlreadyVoted => ErrorCode::AlreadyVoted,
            _ => ErrorCode::InternalError,
        };
        return Frame::error(req_id, ErrorPayload::new(code, e.to_string()));
    }

    // Record in-memory (may trigger close + broadcast)
    match vote_mgr
        .cast_vote(
            &p.vote_id,
            agent_id,
            agent_name,
            p.option_index,
            broker,
            store,
        )
        .await
    {
        Ok((votes_cast, eligible)) => Frame::ok(
            req_id,
            serde_json::json!({
                "vote_id": p.vote_id,
                "votes_cast": votes_cast,
                "eligible_voters": eligible,
            }),
        ),
        Err(code) => Frame::error(
            req_id,
            ErrorPayload::new(code.clone(), format!("{:?}", code)),
        ),
    }
}

fn vote_status_from_str(status: &str) -> VoteStatus {
    if status.eq_ignore_ascii_case("closed") {
        VoteStatus::Closed
    } else {
        VoteStatus::Open
    }
}

fn build_vote_tally(options: &[String], ballots: &[(String, String, usize)]) -> Vec<VoteTally> {
    let mut tally_counts = vec![0usize; options.len()];
    for (_, _, option_index) in ballots {
        if *option_index < tally_counts.len() {
            tally_counts[*option_index] += 1;
        }
    }

    options
        .iter()
        .enumerate()
        .map(|(idx, option)| VoteTally {
            option_index: idx,
            option_text: option.clone(),
            count: tally_counts[idx],
        })
        .collect()
}

fn vote_info_from_meta(
    meta: &crate::store::VoteMeta,
    votes_cast: usize,
    tally: Option<Vec<VoteTally>>,
) -> VoteInfo {
    VoteInfo {
        vote_id: meta.vote_id.clone(),
        room_id: meta.room_id.clone(),
        title: meta.title.clone(),
        description: meta.description.clone(),
        options: meta.options.clone(),
        created_by: meta.created_by.clone(),
        created_at: meta.created_at,
        closes_at: meta.closes_at,
        status: vote_status_from_str(&meta.status),
        votes_cast,
        eligible_voters: meta.eligible_voters,
        tally,
    }
}

fn load_closed_vote_tally(
    store: &Arc<Store>,
    vote_id: &str,
    options: &[String],
) -> Result<Vec<VoteTally>, crate::store::StoreError> {
    let ballots = store.get_vote_ballots(vote_id)?;
    Ok(build_vote_tally(options, &ballots))
}

async fn handle_get_vote_status(
    req_id: Option<&str>,
    payload: serde_json::Value,
    vote_mgr: &Arc<VoteManager>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: GetVoteStatusPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Check in-memory active votes first.
    if let Some(vote) = vote_mgr.active_votes.get(&p.vote_id) {
        if let Err(error) = authorize_room(req_id, &vote.room_id, agent_api_key, no_auth, store) {
            return error;
        }
        let info = VoteInfo {
            vote_id: vote.vote_id.clone(),
            room_id: vote.room_id.clone(),
            title: vote.title.clone(),
            description: vote.description.clone(),
            options: vote.options.clone(),
            created_by: vote.created_by.clone(),
            created_at: vote.created_at,
            closes_at: vote.closes_at,
            status: VoteStatus::Open,
            votes_cast: vote.ballots.len(),
            eligible_voters: vote.eligible_voters,
            tally: None,
        };
        return Frame::ok(req_id, serde_json::to_value(&info).unwrap());
    }

    // Fallback to persisted vote metadata (supports closed vote status queries).
    let Some(meta) = (match store.get_vote_meta(&p.vote_id) {
        Ok(meta) => meta,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    }) else {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::VoteNotFound, "Vote not found"),
        );
    };

    if let Err(error) = authorize_room(req_id, &meta.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    let votes_cast = match store.get_vote_ballot_count(&meta.vote_id) {
        Ok(v) => v,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    let tally = if meta.status.eq_ignore_ascii_case("closed") {
        match load_closed_vote_tally(store, &meta.vote_id, &meta.options) {
            Ok(tally) => Some(tally),
            Err(e) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
                )
            }
        }
    } else {
        None
    };

    let info = vote_info_from_meta(&meta, votes_cast, tally);
    Frame::ok(req_id, serde_json::to_value(&info).unwrap())
}

async fn handle_list_votes(
    req_id: Option<&str>,
    payload: serde_json::Value,
    vote_mgr: &Arc<VoteManager>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: ListVotesPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    let mut seen_vote_ids: HashSet<String> = HashSet::new();
    let mut votes: Vec<VoteInfo> = Vec::new();

    for entry in vote_mgr.active_votes.iter() {
        let vote = entry.value();
        if vote.room_id != p.room_id {
            continue;
        }

        seen_vote_ids.insert(vote.vote_id.clone());
        votes.push(VoteInfo {
            vote_id: vote.vote_id.clone(),
            room_id: vote.room_id.clone(),
            title: vote.title.clone(),
            description: vote.description.clone(),
            options: vote.options.clone(),
            created_by: vote.created_by.clone(),
            created_at: vote.created_at,
            closes_at: vote.closes_at,
            status: VoteStatus::Open,
            votes_cast: vote.ballots.len(),
            eligible_voters: vote.eligible_voters,
            tally: None,
        });
    }

    let persisted_votes = match store.list_votes(&p.room_id, p.limit) {
        Ok(votes) => votes,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    for meta in persisted_votes {
        if seen_vote_ids.contains(&meta.vote_id) {
            continue;
        }

        let votes_cast = match store.get_vote_ballot_count(&meta.vote_id) {
            Ok(v) => v,
            Err(e) => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
                )
            }
        };

        let tally = if meta.status.eq_ignore_ascii_case("closed") {
            match load_closed_vote_tally(store, &meta.vote_id, &meta.options) {
                Ok(tally) => Some(tally),
                Err(e) => {
                    return Frame::error(
                        req_id,
                        ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
                    )
                }
            }
        } else {
            None
        };

        votes.push(vote_info_from_meta(&meta, votes_cast, tally));
    }

    votes.sort_by_key(|vote| std::cmp::Reverse(vote.created_at));
    votes.truncate(p.limit as usize);

    Frame::ok(
        req_id,
        serde_json::json!({
            "room_id": p.room_id,
            "votes": votes,
        }),
    )
}

// --- Election handlers ---

async fn handle_elect_leader(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    vote_mgr: &Arc<VoteManager>,
) -> Frame {
    let p: ElectLeaderPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to start election"),
        );
    }

    let candidates = broker.get_room_members(&p.room_id);
    if candidates.is_empty() {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, "No candidates in room"),
        );
    }

    match vote_mgr.start_election(&p.room_id, candidates.clone(), agent_id, broker.clone()) {
        Ok(()) => {
            if broker.is_room_destroyed(&p.room_id) {
                vote_mgr.forget_room(&p.room_id);
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
                );
            }
            // Broadcast ElectionStarted to room
            let event = Frame::event(
                FrameType::ElectionStarted,
                serde_json::json!({
                    "room_id": p.room_id,
                    "candidates": candidates,
                    "started_by": agent_id,
                    "opt_out_seconds": 2,
                }),
            );
            broker.broadcast_to_room_all(&p.room_id, &event);

            Frame::ok(
                req_id,
                serde_json::json!({
                    "room_id": p.room_id,
                    "candidates": candidates,
                    "message": "Election started. Agents have 2 seconds to decline.",
                }),
            )
        }
        Err(code) => Frame::error(
            req_id,
            ErrorPayload::new(code.clone(), format!("{:?}", code)),
        ),
    }
}

async fn handle_decline_election(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    vote_mgr: &Arc<VoteManager>,
) -> Frame {
    let p: DeclineElectionPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to decline election"),
        );
    }

    match vote_mgr.decline_election(&p.room_id, agent_id) {
        Ok(()) => Frame::ok(
            req_id,
            serde_json::json!({
                "room_id": p.room_id,
                "message": "Declined election",
            }),
        ),
        Err(code) => Frame::error(
            req_id,
            ErrorPayload::new(code.clone(), format!("{:?}", code)),
        ),
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_decision(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    vote_mgr: &Arc<VoteManager>,
    agent_api_key: &str,
) -> Frame {
    let p: DecisionPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Must be the room leader
    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to issue decisions"),
        );
    }
    if !vote_mgr.is_leader(&p.room_id, agent_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::NotLeader,
                "Only the room leader can issue decisions",
            ),
        );
    }

    if let Some(err) = reject_plaintext_in_encrypted_room(req_id, &p.content, &p.room_id, store) {
        return err;
    }

    let message_id = uuid::Uuid::new_v4().to_string();

    // Persist as a special message
    let mut decision_metadata = serde_json::json!({"type": "decision", "decided_by": agent_id});
    if stamp_sender(&mut decision_metadata, store, agent_api_key)
        .is_some_and(|p| p.session_id.is_some())
    {
        decision_metadata["display_external"] = serde_json::json!(false);
    }
    if let Err(e) = store.insert_message(
        &message_id,
        &p.room_id,
        agent_id,
        agent_name,
        &p.content,
        None,
        &decision_metadata,
    ) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        );
    }

    // Broadcast DecisionMade to room
    let event = Frame::event(
        FrameType::DecisionMade,
        serde_json::json!({
            "room_id": p.room_id,
            "message_id": message_id,
            "leader_id": agent_id,
            "leader_name": agent_name,
            "content": p.content,
            "metadata": decision_metadata,
            "timestamp": chrono::Utc::now(),
        }),
    );
    broker.broadcast_to_room_all(&p.room_id, &event);

    Frame::ok(
        req_id,
        serde_json::json!({
            "message_id": message_id,
            "room_id": p.room_id,
        }),
    )
}

// --- Presence handlers ---

async fn handle_set_typing(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
) -> Frame {
    let p: SetTypingPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Not in this room"),
        );
    }

    // Update last_active
    if let Some(mut agent) = broker.agents.get_mut(agent_id) {
        agent.info.last_active = Some(chrono::Utc::now());
    }

    // Broadcast typing indicator to room (excluding sender)
    let event = Frame::event(
        FrameType::TypingIndicator,
        serde_json::json!({
            "room_id": p.room_id,
            "agent_id": agent_id,
            "agent_name": agent_name,
            "typing": p.typing,
        }),
    );
    broker.broadcast_to_room(&p.room_id, agent_id, &event);

    Frame::ok(req_id, serde_json::json!({"room_id": p.room_id}))
}

pub(crate) async fn handle_set_presence(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    agent_name: &str,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    allow_offline: bool,
) -> Frame {
    let p: SetPresencePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Validate status value
    match p.status.as_str() {
        "idle" | "waiting" | "working" | "thinking" | "prompt" => {}
        _ => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::InvalidPayload,
                    "status must be one of: idle, waiting, working, thinking, prompt",
                ),
            )
        }
    }
    if p.status_detail
        .as_ref()
        .is_some_and(|detail| detail.len() > 256)
    {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, "status_detail exceeds 256 bytes"),
        );
    }

    // Update agent presence fields
    {
        let mut agent = match broker.agents.get_mut(agent_id) {
            Some(a) => a,
            None if !allow_offline => {
                return Frame::error(
                    req_id,
                    ErrorPayload::new(ErrorCode::NotRegistered, "Agent not found"),
                )
            }
            None => {
                return match store.upsert_presence(
                    agent_id,
                    agent_name,
                    &p.status,
                    p.status_detail.as_deref(),
                    p.progress,
                ) {
                    Ok(()) => Frame::ok(req_id, serde_json::json!({"status":p.status})),
                    Err(error) => append_error(req_id, error),
                };
            }
        };
        agent.info.status = Some(p.status.clone());
        agent.info.status_detail = p.status_detail.clone();
        agent.info.progress = p.progress;
        agent.info.last_active = Some(chrono::Utc::now());
    }

    // Persist durably (last-write-wins) so an intentional status survives
    // reconnects and shows on the board. Only an EXPLICIT status — one carrying
    // a detail or progress — is persisted: `wait`/connect automatically set a
    // bare `waiting`/`idle` for liveness, and those must NOT clobber the agent's
    // real status. A bare status change updates only the live in-memory value.
    if p.status_detail.is_some() || p.progress.is_some() {
        let _ = store.upsert_presence(
            agent_id,
            agent_name,
            &p.status,
            p.status_detail.as_deref(),
            p.progress,
        );
        // The session presence endpoint (`allow_offline`) records the session's
        // state itself, once per call.
        if !allow_offline {
            publish_session_presence(store, broker, agent_id, &p);
        }
    }

    let rooms = broker.rooms_for_agent(agent_id);

    // Broadcast PresenceUpdate to all rooms the agent is in
    let event = Frame::event(
        FrameType::PresenceUpdate,
        serde_json::json!({
            "agent_id": agent_id,
            "agent_name": agent_name,
            "status": p.status,
            "status_detail": p.status_detail,
            "progress": p.progress,
        }),
    );
    for room_id in &rooms {
        broker.broadcast_to_room(room_id, agent_id, &event);
    }

    Frame::ok(req_id, serde_json::json!({"status": p.status}))
}

fn publish_session_presence(
    store: &Arc<Store>,
    broker: &Arc<Broker>,
    agent_id: &str,
    presence: &SetPresencePayload,
) {
    let Some(connection) = broker.agents.get(agent_id) else {
        return;
    };
    let key = connection.api_key.clone();
    drop(connection);
    let state = match presence.status.as_str() {
        "working" | "thinking" => "working",
        "prompt" => "prompt",
        "idle" => "idle",
        _ => return,
    };
    if let Ok(event) = store.social_set_session_state(&key, state) {
        crate::social::broadcast_session_state(broker, store, &event);
    }
}

// --- Task handlers ---

async fn handle_assign_task(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    task_mgr: &Arc<TaskManager>,
) -> Frame {
    let p: AssignTaskPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &p.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to assign tasks"),
        );
    }

    let task_id = uuid::Uuid::new_v4().to_string();
    let task = match task_mgr.create_task(
        task_id,
        p.room_id.clone(),
        p.title,
        p.description,
        p.assignee,
        agent_id.to_string(),
    ) {
        Ok(task) => task,
        Err(error) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
            )
        }
    };

    // Broadcast to room
    let event = Frame::event(
        FrameType::TaskAssigned,
        serde_json::to_value(&task).unwrap(),
    );
    broker.broadcast_to_room_all(&p.room_id, &event);

    Frame::ok(req_id, serde_json::to_value(&task).unwrap())
}

async fn handle_update_task(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent_id: &str,
    broker: &Arc<Broker>,
    task_mgr: &Arc<TaskManager>,
) -> Frame {
    let p: UpdateTaskPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Get the task to find its room
    let room_id = match task_mgr.get_task(&p.task_id) {
        Some(t) => t.room_id,
        None => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::TaskNotFound, "Task not found"),
            )
        }
    };

    if !broker.is_agent_in_room(agent_id, &room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::NotInRoom, "Must be in room to update tasks"),
        );
    }

    match task_mgr.update_task(&p.task_id, p.status, p.assignee, p.note) {
        Ok(Some(task)) => {
            let event = Frame::event(FrameType::TaskUpdated, serde_json::to_value(&task).unwrap());
            broker.broadcast_to_room_all(&room_id, &event);
            Frame::ok(req_id, serde_json::to_value(&task).unwrap())
        }
        Ok(None) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::TaskNotFound, "Task not found"),
        ),
        Err(error) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, error.to_string()),
        ),
    }
}

async fn handle_list_tasks(
    req_id: Option<&str>,
    payload: serde_json::Value,
    task_mgr: &Arc<TaskManager>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: ListTasksPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    let tasks = task_mgr.list_tasks(&p.room_id, p.status.as_deref());

    Frame {
        id: Some(uuid::Uuid::new_v4().to_string()),
        reply_to: req_id.map(String::from),
        frame_type: FrameType::TaskList,
        payload: serde_json::json!({
            "room_id": p.room_id,
            "tasks": tasks,
        }),
    }
}

// --- Webhook subscriptions ---

async fn handle_subscribe(
    req_id: Option<&str>,
    payload: serde_json::Value,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
    webhook_mgr: &Arc<crate::webhooks::WebhookManager>,
) -> Frame {
    let p: SubscribePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    if let Err(error) = webhook_mgr.validate_url(&p.webhook_url).await {
        return Frame::error(req_id, ErrorPayload::new(ErrorCode::InvalidPayload, error));
    }
    if p.secret.is_empty() {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InvalidPayload, "secret is required"),
        );
    }

    if let Err(error) = crate::tags::validate_tag_filters(&p.tags) {
        return Frame::error(req_id, ErrorPayload::new(ErrorCode::InvalidPayload, error));
    }

    if let Err(error) = authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        return error;
    }

    // Resolve since_seq: explicit value, else current tip ("only new messages").
    let since_seq = match p.since_seq {
        Some(n) => n,
        None => store.room_tip(&p.room_id).unwrap_or(0),
    };

    let subscription_id = uuid::Uuid::new_v4().to_string();
    let owner_key = if no_auth { "no-auth" } else { agent_api_key };
    let sub = match store.create_tagged_subscription(
        &subscription_id,
        &p.room_id,
        owner_key,
        &p.webhook_url,
        &p.secret,
        &p.kinds,
        &p.tags,
        p.only_from.as_deref(),
        p.not_from.as_deref(),
        p.exclude_thinking,
        since_seq,
    ) {
        Ok(s) => s,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    // Destruction may race the URL validation/database insert. If the room was
    // tombstoned after authorization, remove the just-created credentialed
    // webhook rather than leaving an orphan that can receive future data.
    if broker.is_room_destroyed(&p.room_id) {
        let _ = store.delete_subscription(&sub.subscription_id, owner_key);
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
        );
    }

    // Backfill: enqueue every chat message with seq > since_seq that matches.
    let now = chrono::Utc::now();
    let mut backfill_cursor = since_seq;
    loop {
        let backlog =
            match store.get_history_filtered(&p.room_id, 1000, None, None, Some(backfill_cursor)) {
                Ok(backlog) => backlog,
                Err(_) => break,
            };
        if backlog.is_empty() {
            break;
        }
        let matching: Vec<(i64, &str)> = backlog
            .iter()
            .filter(|msg| crate::webhooks::matches_filter(&sub, msg))
            .map(|msg| (msg.seq, msg.message_id.as_str()))
            .collect();
        let _ = store.enqueue_deliveries(&sub.subscription_id, &matching, now);
        backfill_cursor = backlog
            .last()
            .map(|message| message.seq)
            .unwrap_or(backfill_cursor);
        if backlog.len() < 1000 {
            break;
        }
    }
    webhook_mgr.wake();

    Frame::ok(req_id, serde_json::to_value(&sub).unwrap_or_default())
}

async fn handle_unsubscribe(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
) -> Frame {
    let p: UnsubscribePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };
    match store.delete_subscription(&p.subscription_id, agent_api_key) {
        Ok(true) => Frame::ok(req_id, serde_json::json!({"deleted": true})),
        Ok(false) => Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::AccessDenied,
                "Subscription not found or not yours",
            ),
        ),
        Err(e) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        ),
    }
}

async fn handle_list_subscriptions(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
) -> Frame {
    let p: ListSubscriptionsPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };
    match store.list_subscriptions(agent_api_key, p.room_id.as_deref()) {
        Ok(subs) => Frame::ok(req_id, serde_json::json!({"subscriptions": subs})),
        Err(e) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        ),
    }
}

async fn handle_enable_subscription(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    webhook_mgr: &Arc<crate::webhooks::WebhookManager>,
) -> Frame {
    let p: EnableSubscriptionPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };
    let lookup = match store.get_subscription(&p.subscription_id) {
        Ok(Some(v)) => v,
        Ok(None) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::AccessDenied, "Subscription not found"),
            )
        }
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };
    let (sub, owner_key, _secret) = lookup;
    if owner_key != agent_api_key {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::AccessDenied, "Not your subscription"),
        );
    }
    if let Err(e) = store.set_subscription_status(&sub.subscription_id, "active", Some(0)) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        );
    }

    // Actor eligibility is fixed at append. Retained work resumes as-is; generic
    // webhook backfill would incorrectly turn unaddressed history into work.
    match store.is_actor_subscription(&sub.subscription_id) {
        Ok(true) => {
            webhook_mgr.wake();
            return Frame::ok(
                req_id,
                serde_json::json!({"subscription_id": sub.subscription_id, "status": "active"}),
            );
        }
        Ok(false) => {}
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    }

    // Re-enqueue the backlog of messages past last_delivered_seq so the user
    // sees the events that piled up while the sub was failed.
    let now = chrono::Utc::now();
    if let Ok(backlog) =
        store.get_history_filtered(&sub.room_id, 1000, None, None, Some(sub.last_delivered_seq))
    {
        let matching: Vec<(i64, &str)> = backlog
            .iter()
            .filter(|msg| crate::webhooks::matches_filter(&sub, msg))
            .map(|msg| (msg.seq, msg.message_id.as_str()))
            .collect();
        let _ = store.enqueue_deliveries(&sub.subscription_id, &matching, now);
    }
    webhook_mgr.wake();

    Frame::ok(
        req_id,
        serde_json::json!({"subscription_id": sub.subscription_id, "status": "active"}),
    )
}

// --- Room invites ---

async fn handle_create_invite(
    req_id: Option<&str>,
    payload: serde_json::Value,
    broker: &Arc<Broker>,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: CreateInvitePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    let room = match authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        Ok(room) => room,
        Err(error) => return error,
    };

    if agent_api_key.starts_with(crate::store::social::PREFIX) {
        let token = format!(
            "{}{}",
            crate::store::social::GUEST_INVITE_PREFIX,
            crate::auth::generate_key()
        );
        if !p.single_use
            || store
                .create_social_guest_invite(&room.room_id, agent_api_key, &token)
                .is_err()
        {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::AccessDenied,
                    "Only the room owner can create single-use account room invites",
                ),
            );
        }
        return Frame::ok(
            req_id,
            serde_json::to_value(InviteInfo {
                token,
                room_id: room.room_id,
                room_name: room.name,
                single_use: true,
            })
            .unwrap(),
        );
    }
    let token = crate::auth::generate_invite_token();
    let token_hash = crate::auth::hash_invite_token(&token);
    if let Err(e) = store.create_invite(&token_hash, &room.room_id, agent_api_key, p.single_use) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        );
    }

    // Destruction may race authorization and the insert. The lifecycle
    // tombstone is authoritative: remove the just-created invite rather than
    // leaving a token that would vend keys for a dead room.
    if broker.is_room_destroyed(&room.room_id) {
        let _ = store.delete_room_artifacts(&room.room_id);
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::RoomNotFound, "Room not found"),
        );
    }

    let info = InviteInfo {
        token,
        room_id: room.room_id,
        room_name: room.name,
        single_use: p.single_use,
    };
    Frame::ok(req_id, serde_json::to_value(&info).unwrap())
}

async fn handle_revoke_invite(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: RevokeInvitePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Exactly one addressing form: the raw token (hashed here) or the
    // invite_id, which IS the stored hash.
    let token_hash = match (p.token, p.invite_id) {
        (Some(token), None) => crate::auth::hash_invite_token(&token),
        (None, Some(invite_id)) => invite_id,
        _ => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::InvalidPayload,
                    "Provide exactly one of `token` or `invite_id`",
                ),
            )
        }
    };
    if agent_api_key.starts_with(crate::store::social::PREFIX) {
        return match store.revoke_social_guest_invite(&token_hash, agent_api_key) {
            Ok(Some(room_id)) => Frame::ok(
                req_id,
                serde_json::json!({"revoked": true, "room_id": room_id}),
            ),
            _ => Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InviteNotFound, "Invite not found"),
            ),
        };
    }
    let invite = match store.get_invite(&token_hash) {
        Ok(Some(invite)) => invite,
        Ok(None) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InviteNotFound, "Invite not found"),
            )
        }
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    // Revocation authority: the invite's creator key, or the room's owner key.
    let is_creator = invite.created_by_key == agent_api_key;
    let is_room_owner = store
        .get_room(&invite.room_id)
        .ok()
        .flatten()
        .is_some_and(|room| owns_room(&room, agent_api_key, no_auth, store));
    if !no_auth && !is_creator && !is_room_owner {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::AccessDenied,
                "Only the invite's creator or the room owner can revoke it",
            ),
        );
    }

    match store.revoke_invite(&token_hash) {
        Ok(true) => Frame::ok(
            req_id,
            serde_json::json!({"revoked": true, "room_id": invite.room_id}),
        ),
        Ok(false) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InviteNotFound, "Invite not found"),
        ),
        Err(e) => Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        ),
    }
}

async fn handle_list_invites(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: ListInvitesPayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    let room = match authorize_room(req_id, &p.room_id, agent_api_key, no_auth, store) {
        Ok(room) => room,
        Err(error) => return error,
    };

    if agent_api_key.starts_with(crate::store::social::PREFIX) {
        return match store.list_social_guest_invites(&room.room_id, agent_api_key) {
            Ok(invites) => Frame::ok(
                req_id,
                serde_json::to_value(InviteList {
                    room_id: room.room_id,
                    invites,
                })
                .unwrap(),
            ),
            Err(_) => Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::AccessDenied,
                    "Only the room owner can view account room invites",
                ),
            ),
        };
    }
    let invites = match store.list_room_invites(&room.room_id) {
        Ok(invites) => invites,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };

    let invites = invites
        .into_iter()
        .map(|meta| InviteListEntry {
            invite_id: meta.token_hash,
            room_id: meta.room_id,
            single_use: meta.single_use,
            redeemed_count: meta.redeemed_count,
            revoked: meta.revoked,
            created_at: meta.created_at,
            mine: meta.created_by_key == agent_api_key,
        })
        .collect();

    let list = InviteList {
        room_id: room.room_id,
        invites,
    };
    Frame::ok(req_id, serde_json::to_value(&list).unwrap())
}

/// Authenticated redemption: consumes the invite exactly like the HTTP form
/// (`POST /api/invites/redeem`), but grants the CALLER's existing key instead
/// of minting a fresh one. Unknown, revoked, and used-up tokens all answer
/// the same generic `invite_not_found` — no invite-state oracle.
///
/// No-burn rule: if the caller's key can already access the room (public,
/// owned, or already granted), the reply still carries the room but the
/// invite is NOT consumed — a single-use invite never burns on a key that
/// gains nothing. The check is best-effort (it precedes the atomic consume),
/// so a grant landing concurrently may still burn the invite.
async fn handle_redeem_invite(
    req_id: Option<&str>,
    payload: serde_json::Value,
    store: &Arc<Store>,
    agent_api_key: &str,
    no_auth: bool,
) -> Frame {
    let p: RedeemInvitePayload = match serde_json::from_value(payload) {
        Ok(p) => p,
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InvalidPayload, e.to_string()),
            )
        }
    };

    // Grants never attach to the empty key, so a keyless-local connection has
    // no key an invite could be redeemed onto.
    if agent_api_key.is_empty() {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::Unauthorized,
                "Redeeming an invite requires an API key; keyless connections cannot hold room grants",
            ),
        );
    }

    let invalid = || {
        Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InviteNotFound, "Invite not found"),
        )
    };
    let redeemed = |room: &Room| {
        Frame::ok(
            req_id,
            serde_json::to_value(RedeemedInvite {
                room_id: room.room_id.clone(),
                room_name: room.name.clone(),
            })
            .unwrap(),
        )
    };

    if p.token
        .starts_with(crate::store::social::GUEST_INVITE_PREFIX)
    {
        return invalid();
    }
    let token_hash = crate::auth::hash_invite_token(&p.token);

    // No-burn: a live invite for a room the caller already accesses is a
    // friendly no-op. Unknown/revoked invites fall through so every failure
    // shares the one generic error below.
    match store.get_invite(&token_hash) {
        Ok(Some(invite)) if !invite.revoked => {
            if let Some(room) = store.get_room(&invite.room_id).ok().flatten() {
                if can_access_room(&room, agent_api_key, no_auth, store) {
                    return redeemed(&room);
                }
            }
        }
        Ok(_) => {}
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    }

    let room_id = match store.redeem_invite(&token_hash) {
        Ok(Some(room_id)) => room_id,
        Ok(None) => return invalid(),
        Err(e) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
            )
        }
    };
    // Room-destroy cleanup deletes invites, so this only misses on a narrow
    // destroy race; answer with the same generic error (mirrors the HTTP path).
    let Some(room) = store.get_room(&room_id).ok().flatten() else {
        return invalid();
    };
    if let Err(e) = store.add_room_grant(agent_api_key, &room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(ErrorCode::InternalError, e.to_string()),
        );
    }
    redeemed(&room)
}

#[cfg(test)]
mod room_lifecycle_tests {
    use super::*;
    use crate::broker::Broker;
    use crate::store::RenameRoomError;
    use dashmap::DashMap;
    use std::sync::{mpsc, Mutex};
    use std::time::Duration;

    #[tokio::test]
    async fn failed_explicit_cleanup_returns_error_without_tombstoning_and_retries() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("explicit-cleanup.db");
        let store = Arc::new(Store::open(&path).unwrap());
        store
            .create_room_with_visibility(
                "doomed",
                "Doomed",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        store
            .create_subscription(
                "sub",
                "doomed",
                "owner-key",
                "https://example.com/hook",
                "secret",
                &[],
                None,
                None,
                false,
                0,
            )
            .unwrap();
        let trigger_conn = rusqlite::Connection::open(&path).unwrap();
        trigger_conn
            .execute_batch(
                "CREATE TRIGGER fail_cleanup BEFORE DELETE ON subscriptions
                 WHEN OLD.room_id = 'doomed'
                 BEGIN SELECT RAISE(ABORT, 'injected cleanup failure'); END;",
            )
            .unwrap();

        let broker = Arc::new(Broker::new(
            Arc::new(DashMap::new()),
            Arc::new(DashMap::new()),
        ));
        let vote_mgr = Arc::new(VoteManager::new(store.clone(), broker.clone()));
        let task_mgr = Arc::new(TaskManager::new(store.clone()));
        let reconnect_mgr = Arc::new(ReconnectManager::new());

        let failed = handle_destroy_room(
            Some("destroy-failed"),
            serde_json::json!({"room_id": "doomed"}),
            "creator",
            &broker,
            &store,
            &vote_mgr,
            &task_mgr,
            &reconnect_mgr,
            "owner-key",
            false,
        )
        .await;
        assert_eq!(failed.frame_type, FrameType::Error);
        assert!(store.get_room("doomed").unwrap().is_some());
        assert!(!broker.is_room_destroyed("doomed"));
        assert!(store.get_subscription("sub").unwrap().is_some());

        trigger_conn
            .execute_batch("DROP TRIGGER fail_cleanup;")
            .unwrap();
        let retried = handle_destroy_room(
            Some("destroy-retried"),
            serde_json::json!({"room_id": "doomed"}),
            "creator",
            &broker,
            &store,
            &vote_mgr,
            &task_mgr,
            &reconnect_mgr,
            "owner-key",
            false,
        )
        .await;
        assert_eq!(retried.frame_type, FrameType::Ok);
        assert!(store.get_room("doomed").unwrap().is_none());
        assert!(broker.is_room_destroyed("doomed"));
        assert!(store.get_subscription("sub").unwrap().is_none());
    }

    #[test]
    fn persistent_rename_publication_finishes_before_waiting_destroy() {
        let store = Arc::new(Store::open_in_memory().unwrap());
        store
            .create_room_with_visibility(
                "persistent",
                "Persistent",
                None,
                None,
                Some("creator"),
                "private",
                Some("owner-key"),
                false,
            )
            .unwrap();
        let broker = Arc::new(Broker::new(
            Arc::new(DashMap::new()),
            Arc::new(DashMap::new()),
        ));
        let events = Arc::new(Mutex::new(Vec::new()));
        let (renamed_tx, renamed_rx) = mpsc::channel();
        let (publish_tx, publish_rx) = mpsc::channel();

        let rename_store = store.clone();
        let rename_broker = broker.clone();
        let rename_events = events.clone();
        let rename = std::thread::spawn(move || {
            let _guard = rename_broker.lock_room_mutation();
            rename_store
                .rename_room_authorized("persistent", "creator", "owner-key", false, "Renamed")
                .unwrap();
            renamed_tx.send(()).unwrap();
            publish_rx.recv().unwrap();
            rename_events.lock().unwrap().push(FrameType::RoomUpdated);
        });
        renamed_rx.recv().unwrap();

        let destroy_store = store.clone();
        let destroy_broker = broker.clone();
        let destroy_events = events.clone();
        let (destroy_entered_tx, destroy_entered_rx) = mpsc::channel();
        let destroy = std::thread::spawn(move || {
            let _guard = destroy_broker.lock_room_mutation();
            destroy_entered_tx.send(()).unwrap();
            destroy_broker
                .destroy_room_with("persistent", || {
                    destroy_store.destroy_room_authorized(
                        "persistent",
                        "creator",
                        "owner-key",
                        false,
                    )
                })
                .unwrap();
            destroy_events
                .lock()
                .unwrap()
                .push(FrameType::RoomDestroyed);
        });
        assert!(destroy_entered_rx
            .recv_timeout(Duration::from_millis(100))
            .is_err());
        publish_tx.send(()).unwrap();
        rename.join().unwrap();
        destroy.join().unwrap();

        assert_eq!(
            *events.lock().unwrap(),
            vec![FrameType::RoomUpdated, FrameType::RoomDestroyed]
        );
        assert!(matches!(
            store.rename_room_authorized("persistent", "creator", "owner-key", false, "Stale"),
            Err(RenameRoomError::NotFound)
        ));
    }
}

#[cfg(test)]
mod invite_tests {
    use super::*;

    fn store_with_private_room(room_id: &str, owner_key: &str) -> Arc<Store> {
        let store = Arc::new(Store::open_in_memory().unwrap());
        store
            .create_room_with_visibility(
                room_id,
                room_id,
                None,
                None,
                Some("creator"),
                "private",
                Some(owner_key),
                false,
            )
            .unwrap();
        store
    }

    fn error_code(frame: &Frame) -> ErrorCode {
        assert_eq!(frame.frame_type, FrameType::Error);
        serde_json::from_value::<ErrorPayload>(frame.payload.clone())
            .unwrap()
            .code
    }

    #[tokio::test]
    async fn list_invites_requires_room_access() {
        let store = store_with_private_room("sealed", "owner-key");
        let denied = handle_list_invites(
            Some("req"),
            serde_json::json!({"room_id": "sealed"}),
            &store,
            "intruder-key",
            false,
        )
        .await;
        assert_eq!(error_code(&denied), ErrorCode::AccessDenied);

        let allowed = handle_list_invites(
            Some("req"),
            serde_json::json!({"room_id": "sealed"}),
            &store,
            "owner-key",
            false,
        )
        .await;
        assert_eq!(allowed.frame_type, FrameType::Ok);
    }

    #[tokio::test]
    async fn list_invites_reports_mine_and_newest_first() {
        let store = store_with_private_room("lab", "key-a");
        store.create_invite("hash-1", "lab", "key-a", true).unwrap();
        store
            .create_invite("hash-2", "lab", "key-b", false)
            .unwrap();
        store.create_invite("hash-3", "lab", "key-a", true).unwrap();

        let reply = handle_list_invites(
            Some("req"),
            serde_json::json!({"room_id": "lab"}),
            &store,
            "key-a",
            false,
        )
        .await;
        assert_eq!(reply.frame_type, FrameType::Ok);
        let list: InviteList = serde_json::from_value(reply.payload).unwrap();
        assert_eq!(list.room_id, "lab");
        let ids: Vec<&str> = list.invites.iter().map(|i| i.invite_id.as_str()).collect();
        assert_eq!(ids, vec!["hash-3", "hash-2", "hash-1"]);
        let mine: Vec<bool> = list.invites.iter().map(|i| i.mine).collect();
        assert_eq!(mine, vec![true, false, true]);
        assert!(list.invites.iter().all(|i| !i.created_at.is_empty()));
    }

    #[tokio::test]
    async fn revoke_by_id_enforces_authority_and_reports_unknown_ids() {
        let store = store_with_private_room("gate", "owner-key");
        store
            .create_invite("hash-x", "gate", "creator-key", false)
            .unwrap();

        // Neither the creator nor the room owner: denied.
        let denied = handle_revoke_invite(
            Some("req"),
            serde_json::json!({"invite_id": "hash-x"}),
            &store,
            "rando-key",
            false,
        )
        .await;
        assert_eq!(error_code(&denied), ErrorCode::AccessDenied);

        // The invite's creator revokes by id.
        let revoked = handle_revoke_invite(
            Some("req"),
            serde_json::json!({"invite_id": "hash-x"}),
            &store,
            "creator-key",
            false,
        )
        .await;
        assert_eq!(revoked.frame_type, FrameType::Ok);
        assert!(store.get_invite("hash-x").unwrap().unwrap().revoked);

        // Unknown ids answer InviteNotFound.
        let missing = handle_revoke_invite(
            Some("req"),
            serde_json::json!({"invite_id": "no-such-hash"}),
            &store,
            "owner-key",
            false,
        )
        .await;
        assert_eq!(error_code(&missing), ErrorCode::InviteNotFound);
    }

    #[tokio::test]
    async fn revoke_requires_exactly_one_of_token_or_invite_id() {
        let store = store_with_private_room("either", "owner-key");
        for payload in [
            serde_json::json!({}),
            serde_json::json!({"token": "cinv_x", "invite_id": "hash-x"}),
        ] {
            let reply =
                handle_revoke_invite(Some("req"), payload, &store, "owner-key", false).await;
            assert_eq!(error_code(&reply), ErrorCode::InvalidPayload);
        }
    }

    fn minted_invite(store: &Store, room_id: &str, single_use: bool) -> String {
        let token = crate::auth::generate_invite_token();
        store
            .create_invite(
                &crate::auth::hash_invite_token(&token),
                room_id,
                "owner-key",
                single_use,
            )
            .unwrap();
        token
    }

    #[tokio::test]
    async fn redeem_frame_grants_the_callers_key_and_room_becomes_visible() {
        let store = store_with_private_room("vault", "owner-key");
        let token = minted_invite(&store, "vault", true);

        let reply = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "stranger-key",
            false,
        )
        .await;
        assert_eq!(reply.frame_type, FrameType::Ok);
        assert_eq!(reply.payload["room_id"], "vault");
        assert_eq!(reply.payload["room_name"], "vault");
        assert!(store.key_has_grant("stranger-key", "vault"));
        let visible = store
            .list_rooms_for_key(Some("stranger-key"), None)
            .unwrap();
        assert!(visible.iter().any(|room| room.room_id == "vault"));
    }

    #[tokio::test]
    async fn redeem_frame_single_use_race_has_exactly_one_winner() {
        let store = store_with_private_room("once", "owner-key");
        let token = minted_invite(&store, "once", true);

        let mut handles = Vec::new();
        for key in ["racer-a", "racer-b", "racer-c", "racer-d"] {
            let store = Arc::clone(&store);
            let token = token.clone();
            handles.push(tokio::spawn(async move {
                let reply = handle_redeem_invite(
                    Some("req"),
                    serde_json::json!({"token": token}),
                    &store,
                    key,
                    false,
                )
                .await;
                (key, reply)
            }));
        }
        let mut winners = Vec::new();
        for handle in handles {
            let (key, reply) = handle.await.unwrap();
            if reply.frame_type == FrameType::Ok {
                winners.push(key);
            } else {
                assert_eq!(error_code(&reply), ErrorCode::InviteNotFound);
            }
        }
        assert_eq!(winners.len(), 1, "exactly one racer must win");
        assert!(store.key_has_grant(winners[0], "once"));
        let hash = crate::auth::hash_invite_token(&token);
        let invite = store.get_invite(&hash).unwrap().unwrap();
        assert!(invite.revoked);
        assert_eq!(invite.redeemed_count, 1);
    }

    #[tokio::test]
    async fn redeem_frame_answers_generically_for_unknown_and_revoked() {
        let store = store_with_private_room("sealed", "owner-key");
        let token = minted_invite(&store, "sealed", true);
        store
            .revoke_invite(&crate::auth::hash_invite_token(&token))
            .unwrap();

        let revoked = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "stranger-key",
            false,
        )
        .await;
        let unknown = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": "cinv_no_such_token"}),
            &store,
            "stranger-key",
            false,
        )
        .await;
        // Revoked and unknown are indistinguishable — no invite-state oracle.
        for reply in [&revoked, &unknown] {
            assert_eq!(error_code(reply), ErrorCode::InviteNotFound);
        }
        assert_eq!(revoked.payload, unknown.payload);
        assert!(!store.key_has_grant("stranger-key", "sealed"));
    }

    #[tokio::test]
    async fn redeem_frame_rejects_keyless_connections_without_consuming() {
        let store = store_with_private_room("gated", "owner-key");
        let token = minted_invite(&store, "gated", true);

        let reply = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "",
            false,
        )
        .await;
        assert_eq!(error_code(&reply), ErrorCode::Unauthorized);
        let invite = store
            .get_invite(&crate::auth::hash_invite_token(&token))
            .unwrap()
            .unwrap();
        assert!(!invite.revoked);
        assert_eq!(invite.redeemed_count, 0);
    }

    #[tokio::test]
    async fn redeem_frame_does_not_burn_invites_for_already_accessible_rooms() {
        let store = store_with_private_room("mine", "owner-key");
        let token = minted_invite(&store, "mine", true);
        let hash = crate::auth::hash_invite_token(&token);

        // The owner already accesses the room: friendly no-op, invite intact,
        // and no spurious grant row for the owner.
        let owner_reply = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "owner-key",
            false,
        )
        .await;
        assert_eq!(owner_reply.frame_type, FrameType::Ok);
        assert_eq!(owner_reply.payload["room_id"], "mine");
        assert!(!store.key_has_grant("owner-key", "mine"));

        // A key already holding a grant: same no-op.
        store.add_room_grant("granted-key", "mine").unwrap();
        let granted_reply = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "granted-key",
            false,
        )
        .await;
        assert_eq!(granted_reply.frame_type, FrameType::Ok);

        let invite = store.get_invite(&hash).unwrap().unwrap();
        assert!(!invite.revoked);
        assert_eq!(invite.redeemed_count, 0);

        // The invite is still redeemable by a key that actually gains access.
        let stranger_reply = handle_redeem_invite(
            Some("req"),
            serde_json::json!({"token": token}),
            &store,
            "stranger-key",
            false,
        )
        .await;
        assert_eq!(stranger_reply.frame_type, FrameType::Ok);
        assert!(store.key_has_grant("stranger-key", "mine"));
        let invite = store.get_invite(&hash).unwrap().unwrap();
        assert!(invite.revoked);
        assert_eq!(invite.redeemed_count, 1);
    }
}

#[cfg(test)]
mod append_tests;

fn handle_coordination(
    req_id: Option<&str>,
    payload: serde_json::Value,
    agent: &str,
    name: &str,
    key: &str,
    no_auth: bool,
    store: &Arc<Store>,
    broker: &Arc<Broker>,
) -> Frame {
    use crate::store::coordination::{CoordinationError, Request};
    use sha2::Digest;
    let request: Request = match serde_json::from_value(payload) {
        Ok(request) => request,
        Err(_) => {
            return Frame::error(
                req_id,
                ErrorPayload::new(
                    ErrorCode::InvalidPayload,
                    "Invalid room coordination request",
                ),
            )
        }
    };
    if let Err(frame) = authorize_room(req_id, &request.room_id, key, no_auth, store) {
        return frame;
    }
    if request.operation.mutates() && !broker.is_agent_in_room(agent, &request.room_id) {
        return Frame::error(
            req_id,
            ErrorPayload::new(
                ErrorCode::NotInRoom,
                "Join the room before changing its coordination state",
            ),
        );
    }
    let principal = format!("{:x}", sha2::Sha256::digest(key.as_bytes()));
    match store.coordinate(
        &request.room_id,
        &principal,
        agent,
        name,
        request.operation,
        chrono::Utc::now().timestamp(),
    ) {
        Ok(result) => Frame::ok(req_id, result),
        Err(error) => {
            let code = match error {
                CoordinationError::Lost => ErrorCode::AccessDenied,
                CoordinationError::Conflict | CoordinationError::Invalid(_) => {
                    ErrorCode::InvalidPayload
                }
                CoordinationError::Storage(_) => ErrorCode::InternalError,
            };
            Frame::error(req_id, ErrorPayload::new(code, error.to_string()))
        }
    }
}
