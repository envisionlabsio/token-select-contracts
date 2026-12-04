// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/**
 * @title PledgeTree
 * @notice Append-only Merkle tree of pledges, built on-chain as pledges arrive. The same algorithm
 *         as the Ethereum deposit contract: depth 20 (1,048,575 pledges), empty leaves are
 *         zero, and each insert stores one node per level that changed.
 *
 *         The source chain builds the tree and sends only its root across. The launch chain
 *         checks each claim against that root, so the pledger list never has to be written or
 *         trusted by a person.
 *
 *         Leaf for a pledge: keccak256(bytes.concat(keccak256(abi.encode(payout, amount)))).
 *         Hashing twice keeps a leaf from ever matching an inner node.
 */
library PledgeTree {
    uint256 internal constant DEPTH = 20;
    /// @dev One less than 2^DEPTH: the incremental insert can't store the 2^DEPTH-th leaf, because a
    ///      full tree's size has no set bit below DEPTH (as in the deposit contract). AuditAgent L-1.
    uint256 internal constant MAX_LEAVES = (1 << DEPTH) - 1;

    struct Tree {
        bytes32[DEPTH] branch;
        uint256 count;
    }

    error TreeFull();

    function leaf(address payout, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(payout, amount))));
    }

    /// @return index Position of the new leaf.
    function insert(Tree storage t, bytes32 leaf_) internal returns (uint256 index) {
        index = t.count;
        if (index >= MAX_LEAVES) revert TreeFull();
        t.count = index + 1;
        uint256 size = index + 1;
        bytes32 node = leaf_;
        for (uint256 level; level < DEPTH; ++level) {
            if (size & 1 == 1) {
                t.branch[level] = node;
                return index;
            }
            node = keccak256(abi.encodePacked(t.branch[level], node));
            size >>= 1;
        }
        // unreachable: a non-full tree always stores at some level
        revert TreeFull();
    }

    function root(Tree storage t) internal view returns (bytes32 node) {
        uint256 size = t.count;
        bytes32 zero;
        for (uint256 level; level < DEPTH; ++level) {
            if (size & 1 == 1) {
                node = keccak256(abi.encodePacked(t.branch[level], node));
            } else {
                node = keccak256(abi.encodePacked(node, zero));
            }
            zero = keccak256(abi.encodePacked(zero, zero));
            size >>= 1;
        }
    }

    /// @notice True when `leaf_` sits at `index` in the tree with `root_`. `proof` has DEPTH siblings.
    function verify(bytes32 root_, bytes32 leaf_, uint256 index, bytes32[] calldata proof) internal pure returns (bool) {
        if (proof.length != DEPTH || index >= MAX_LEAVES) return false;
        bytes32 node = leaf_;
        for (uint256 level; level < DEPTH; ++level) {
            node = (index >> level) & 1 == 1
                ? keccak256(abi.encodePacked(proof[level], node))
                : keccak256(abi.encodePacked(node, proof[level]));
        }
        return node == root_;
    }
}
