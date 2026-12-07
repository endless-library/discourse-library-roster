import LibraryRosterShell from "../components/library-roster-shell";

export default <template>
  <LibraryRosterShell
    @model={{@controller.model}}
    @onUpdate={{@controller.updateModel}}
  />
</template>;
