// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/**
 * @title Independent test: Private Network Hub participant-status gate
 * @notice This file is NOT part of the upstream raylsnetwork/rayls-sovereign-contracts
 *         repository. It was written to check one specific claim made about Rayls in a
 *         third-party article: "A Private Network Operator approves participating
 *         institutions and registers their roles and status on the hub. Only participants
 *         with an active status can transact through the network."
 *
 * It deploys the REAL, unmodified ParticipantStorageV1, ParticipantCoreV1 and
 * MessageSender contracts from this repository (commit pinned in README.md) and drives
 * them only through their own public, access-controlled entry points, the way a Private
 * Network Operator (the only role allowed to call addParticipant/updateStatus) legitimately
 * would. It never attempts to register, activate or send a message without going through
 * those gated functions, and it never tries to read, forge, or bypass any check. Every
 * revert below is the contract's own intended behavior, reproduced to confirm the claim,
 * not a weakness being exploited.
 */

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {RaylsAccessManagerV1} from "../../../privateHub/AccessControl/RaylsAccessManagerV1.sol";
import {RaylsAccessManaged} from "../../../privateHub/AccessControl/RaylsAccessManaged.sol";
import {ParticipantStorageV1} from "../../../privateHub/ParticipantStorage/ParticipantStorageV1.sol";
import {ParticipantCoreV1} from "../../../privateHub/ParticipantStorage/modules/ParticipantCore/ParticipantCoreV1.sol";
import {ParticipantStructs} from "../../../privateHub/ParticipantStorage/libraries/ParticipantStructs.sol";
import "../mocks/MockEndpointForSecurityTest.sol";

import {MessageSender} from "../../../rayls-protocol/modules/MessageSender.sol";
import {ITokenRegistryValidator} from "../../../rayls-protocol/interfaces/ITokenRegistryValidator.sol";
import {SendRequest} from "../../../rayls-protocol-sdk/libraries/MessageLib.sol";
import {NewResourceMetadata, BridgedTransferMetadata, ResourceDeployType, RaylsBridgeableERC} from "../../../rayls-protocol-sdk/RaylsMessage.sol";

/// @dev Minimal stand-in for the token-registry check that MessageSender also performs.
///      It is never exercised in this test: the Hub chain ID is used as the sender chain,
///      and MessageSender only calls the token validator when chainId != privateHubId.
///      It exists only so MessageSender's constructor (which rejects the zero address) can
///      be given a real, deployed contract.
contract NoOpTokenValidator is ITokenRegistryValidator {
    function validateTokenForParticipant(bytes32, uint256) external pure {}
}

contract RaylsHub_ParticipantStatusGate_Test is Test {
    uint256 constant HUB_CHAIN_ID = 1000;
    uint256 constant PARTICIPANT_A = 11; // will be driven through NEW -> ACTIVE -> FROZEN
    uint256 constant PARTICIPANT_B = 22; // counterparty, kept ACTIVE throughout
    uint256 constant UNREGISTERED_CHAIN = 99;

    address owner;
    MockEndpointForSecurityTest endpoint;
    RaylsAccessManagerV1 manager;
    ParticipantStorageV1 participantStorage;
    ParticipantCoreV1 participantCore;
    MessageSender messageSender;
    NoOpTokenValidator tokenValidator;

    function setUp() public {
        owner = address(this);

        endpoint = new MockEndpointForSecurityTest(HUB_CHAIN_ID, HUB_CHAIN_ID);

        RaylsAccessManagerV1 managerImpl = new RaylsAccessManagerV1();
        manager = RaylsAccessManagerV1(
            address(new ERC1967Proxy(address(managerImpl), abi.encodeCall(RaylsAccessManagerV1.initialize, (owner))))
        );
        endpoint.setAuthority(address(manager));

        ParticipantStorageV1 storageImpl = new ParticipantStorageV1();
        participantStorage = ParticipantStorageV1(
            address(
                new ERC1967Proxy(
                    address(storageImpl),
                    abi.encodeCall(ParticipantStorageV1.initialize, (address(endpoint), address(manager)))
                )
            )
        );

        ParticipantCoreV1 coreImpl = new ParticipantCoreV1();
        participantCore = ParticipantCoreV1(
            address(
                new ERC1967Proxy(
                    address(coreImpl),
                    abi.encodeCall(ParticipantCoreV1.initialize, (address(endpoint), address(manager)))
                )
            )
        );

        // Wiring performed by an ADMIN of the Hub's own RaylsAccessManagerV1 (the owner here
        // holds ADMIN because it is the account that deployed and initialized the manager).
        participantCore.setParticipantStorageAddress(address(participantStorage));
        participantStorage.setParticipantCore(address(participantCore));

        tokenValidator = new NoOpTokenValidator();
        messageSender = new MessageSender(
            PARTICIPANT_A, // chainId of this MessageSender instance: a participant chain's own
                           //  node, sending to another participant chain (PARTICIPANT_B).
                           //  (validateMessageParticipants skips the check entirely when the
                           //  *origin* chain id equals the Hub's own id, since the Hub itself
                           //  is not a "participant" - so to exercise the check at all, this
                           //  MessageSender must represent an ordinary participant chain, not
                           //  the Hub.)
            HUB_CHAIN_ID, // privateHubId
            address(participantStorage), // real IParticipantValidator, not a mock
            address(tokenValidator),
            owner, // authorizedEndpoint: we act as the endpoint ourselves to isolate the
                   //  participant-status check, same role MockEndpointForSecurityTest plays
                   //  in the upstream security test suite
            owner,
            address(0)
        );
    }

    /// @dev Registers a participant the way the Hub operator does, leaving it at its
    ///      default Status.NEW (the status assigned on creation; see ParticipantCoreV1.addParticipant).
    function _register(uint256 chainId, string memory ownerId) internal {
        participantStorage.addParticipant(
            ParticipantStructs.ParticipantData({
                chainId: chainId,
                role: ParticipantStructs.Role.PARTICIPANT,
                ownerId: ownerId,
                name: ownerId,
                allowedToBroadcast: true
            })
        );
    }

    // ===================================================================
    // 1) A freshly registered participant starts at Status.NEW, not ACTIVE.
    // ===================================================================
    function test_newlyRegisteredParticipant_defaultsToNewStatus() public {
        _register(PARTICIPANT_A, "Bank A");
        ParticipantStructs.Participant memory p = participantStorage.getParticipant(PARTICIPANT_A);
        assertEq(uint8(p.status), uint8(ParticipantStructs.Status.NEW));
    }

    // ===================================================================
    // 2) validateParticipantStatus (the function MessageSender consults before every send)
    //    reverts for a participant that is registered but not yet ACTIVE.
    // ===================================================================
    function test_validateParticipantStatus_revertsWhileStatusIsNew() public {
        _register(PARTICIPANT_A, "Bank A");
        vm.expectRevert(bytes("ParticipantCore: Participant not in an active status"));
        participantStorage.validateParticipantStatus(PARTICIPANT_A);
    }

    // ===================================================================
    // 3) It reverts with a different, more specific reason for a chain ID that was
    //    never registered at all.
    // ===================================================================
    function test_validateParticipantStatus_revertsForUnregisteredChain() public {
        vm.expectRevert(bytes("ParticipantCore: Participant not registered"));
        participantStorage.validateParticipantStatus(UNREGISTERED_CHAIN);
    }

    // ===================================================================
    // 4) Once the Hub operator calls updateStatus(..., ACTIVE), the same check passes.
    // ===================================================================
    function test_validateParticipantStatus_passesOnceActivated() public {
        _register(PARTICIPANT_A, "Bank A");
        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.ACTIVE);
        participantStorage.validateParticipantStatus(PARTICIPANT_A); // must not revert
        ParticipantStructs.Participant memory p = participantStorage.getParticipant(PARTICIPANT_A);
        assertEq(uint8(p.status), uint8(ParticipantStructs.Status.ACTIVE));
    }

    // ===================================================================
    // 5) Freezing an already-active participant (e.g. a sanctioned or offboarded
    //    institution) brings the same revert straight back.
    // ===================================================================
    function test_validateParticipantStatus_revertsAgainAfterFreeze() public {
        _register(PARTICIPANT_A, "Bank A");
        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.ACTIVE);
        participantStorage.validateParticipantStatus(PARTICIPANT_A); // active: passes

        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.FROZEN);
        vm.expectRevert(bytes("ParticipantCore: Participant not in an active status"));
        participantStorage.validateParticipantStatus(PARTICIPANT_A);
    }

    // ===================================================================
    // 6) Only an authorized caller (here: the account holding ADMIN on the Hub's
    //    RaylsAccessManagerV1) may register a participant or change its status at all.
    //    An ordinary address has no path to activate itself.
    // ===================================================================
    function test_addParticipant_revertsForUnauthorizedCaller() public {
        address outsider = makeAddr("outsider");
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(RaylsAccessManaged.RaylsAccessManaged__Unauthorized.selector, outsider));
        _register(PARTICIPANT_A, "Bank A");
    }

    function test_updateStatus_revertsForUnauthorizedCaller() public {
        _register(PARTICIPANT_A, "Bank A");
        address outsider = makeAddr("outsider");
        vm.prank(outsider);
        vm.expectRevert(abi.encodeWithSelector(RaylsAccessManaged.RaylsAccessManaged__Unauthorized.selector, outsider));
        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.ACTIVE);
    }

    // ===================================================================
    // 7) End-to-end through the real message path: MessageSender.prepareMessage(), the
    //    function EndpointV1.send() calls on every outbound message, consults the very
    //    same real ParticipantStorageV1/ParticipantCoreV1 deployed above. A message whose
    //    destination chain is not an ACTIVE participant is rejected before it is ever
    //    assembled; once that destination is activated, the identical call succeeds.
    // ===================================================================
    function _sendRequest(uint256 dstChainId) internal pure returns (SendRequest memory) {
        return SendRequest({
            dstChainId: dstChainId,
            destination: address(0x1234),
            payload: bytes("hello"),
            resourceId: bytes32(0),
            newResourceMetadata: NewResourceMetadata({
                valid: false,
                resourceDeployType: ResourceDeployType.BYTECODE,
                bytecode: bytes(""),
                factoryTemplate: RaylsBridgeableERC.CUSTOM,
                initializerParams: bytes("")
            }),
            lockData: bytes(""),
            revertDataSender: bytes(""),
            revertDataReceiver: bytes(""),
            transferMetadata: BridgedTransferMetadata({
                assetType: RaylsBridgeableERC.CUSTOM,
                id: 0,
                from: address(0),
                to: address(0),
                tokenAddress: address(0),
                amount: 0
            })
        });
    }

    function test_prepareMessage_revertsWhileDestinationIsNotActive() public {
        _register(PARTICIPANT_A, "Bank A"); // the sending chain itself must also be active
        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.ACTIVE);
        _register(PARTICIPANT_B, "Bank B"); // destination registered but left at NEW

        vm.expectRevert(bytes("ParticipantCore: Participant not in an active status"));
        messageSender.prepareMessage(_sendRequest(PARTICIPANT_B), owner);
    }

    function test_prepareMessage_succeedsOnceDestinationIsActive() public {
        _register(PARTICIPANT_A, "Bank A");
        participantStorage.updateStatus(PARTICIPANT_A, ParticipantStructs.Status.ACTIVE);
        _register(PARTICIPANT_B, "Bank B");
        participantStorage.updateStatus(PARTICIPANT_B, ParticipantStructs.Status.ACTIVE);

        (, bytes32 messageId, uint256 nonce) = messageSender.prepareMessage(_sendRequest(PARTICIPANT_B), owner);
        assertEq(nonce, 1);
        assertTrue(messageId != bytes32(0));
    }

    function test_prepareMessage_revertsWhileOriginIsNotActive() public {
        // The sending chain's own node is registered but not yet activated; the
        // destination is fully active. The send must still be rejected, because
        // the check is symmetric: both ends of a message must be active participants.
        _register(PARTICIPANT_B, "Bank B");
        participantStorage.updateStatus(PARTICIPANT_B, ParticipantStructs.Status.ACTIVE);
        _register(PARTICIPANT_A, "Bank A"); // left at NEW

        vm.expectRevert(bytes("ParticipantCore: Participant not in an active status"));
        messageSender.prepareMessage(_sendRequest(PARTICIPANT_B), owner);
    }
}
